//! Native subtitle helpers belong to an app-owned Windows Job, never to a process-name scan.
use std::{
    cell::RefCell,
    collections::HashMap,
    io,
    os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle},
    process::{Child, Command, ExitStatus, Output, Stdio},
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, LazyLock, Mutex,
    },
};
use windows_sys::Win32::System::JobObjects::{
    AssignProcessToJobObject, CreateJobObjectW, JobObjectExtendedLimitInformation,
    SetInformationJobObject, TerminateJobObject, JOBOBJECT_EXTENDED_LIMIT_INFORMATION,
    JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
};

struct Run {
    job: OwnedHandle,
    cancelled: AtomicBool,
}

struct Entry {
    run: Arc<Run>,
    claimed: bool,
}

#[derive(Default)]
struct Registry {
    background: Option<OwnedHandle>,
    runs: HashMap<u32, Entry>,
    next: u32,
}

static REGISTRY: LazyLock<Mutex<Registry>> = LazyLock::new(|| Mutex::new(Registry::default()));
static EXITING: AtomicBool = AtomicBool::new(false);
thread_local! {
    static CURRENT: RefCell<Option<Arc<Run>>> = const { RefCell::new(None) };
}

fn registry() -> std::sync::MutexGuard<'static, Registry> {
    REGISTRY
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn new_job() -> io::Result<OwnedHandle> {
    let raw = unsafe { CreateJobObjectW(std::ptr::null(), std::ptr::null()) };
    if raw.is_null() {
        return Err(io::Error::last_os_error());
    }
    let job = unsafe { OwnedHandle::from_raw_handle(raw) };
    let mut limits: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = unsafe { std::mem::zeroed() };
    limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    let ok = unsafe {
        SetInformationJobObject(
            job.as_raw_handle(),
            JobObjectExtendedLimitInformation,
            (&limits as *const JOBOBJECT_EXTENDED_LIMIT_INFORMATION).cast(),
            std::mem::size_of_val(&limits) as u32,
        )
    };
    if ok == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(job)
}

pub(crate) const CANCELLED: &str = "字幕任务已停止，原文件和已完成的结果已保留";

fn stop_job(job: &OwnedHandle) -> io::Result<()> {
    if unsafe { TerminateJobObject(job.as_raw_handle(), 1) } == 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(())
    }
}

#[tauri::command]
pub fn prepare_local_subtitle_run() -> Result<u32, String> {
    let mut all = registry();
    if EXITING.load(Ordering::Acquire) {
        return Err(CANCELLED.into());
    }
    all.next = all
        .next
        .checked_add(1)
        .ok_or("字幕任务编号已用尽，请重启应用")?;
    let token = all.next;
    let job = new_job().map_err(|e| format!("无法初始化字幕进程：{e}"))?;
    all.runs.insert(
        token,
        Entry {
            run: Arc::new(Run {
                job,
                cancelled: AtomicBool::new(false),
            }),
            claimed: false,
        },
    );
    Ok(token)
}

#[tauri::command]
pub fn cancel_local_subtitle_run(token: u32) -> Result<bool, String> {
    let mut all = registry();
    let Some(entry) = all.runs.get(&token) else {
        return Ok(false);
    };
    stop_job(&entry.run.job).map_err(|e| format!("无法停止字幕进程：{e}"))?;
    entry.run.cancelled.store(true, Ordering::Release);
    if !entry.claimed {
        all.runs.remove(&token);
    }
    Ok(true)
}

pub(crate) struct RunGuard {
    token: u32,
    run: Arc<Run>,
}

impl RunGuard {
    pub(crate) fn claim(token: Option<u32>) -> Result<Self, String> {
        let token = match token {
            Some(token) => token,
            None => prepare_local_subtitle_run()?,
        };
        let mut all = registry();
        let entry = all.runs.get_mut(&token).ok_or(CANCELLED)?;
        if entry.claimed || !entry.run.active() {
            return Err(CANCELLED.into());
        }
        entry.claimed = true;
        Ok(Self {
            token,
            run: entry.run.clone(),
        })
    }

    pub(crate) fn scoped<T>(&self, f: impl FnOnce() -> T) -> T {
        struct Previous(Option<Arc<Run>>);
        impl Drop for Previous {
            fn drop(&mut self) {
                CURRENT.with(|slot| {
                    slot.replace(self.0.take());
                });
            }
        }
        let _restore = Previous(CURRENT.with(|slot| slot.replace(Some(self.run.clone()))));
        f()
    }

    pub(crate) fn active(&self) -> bool {
        self.run.active()
    }
}

impl Drop for RunGuard {
    fn drop(&mut self) {
        registry().runs.remove(&self.token);
    }
}

impl Run {
    fn active(&self) -> bool {
        !EXITING.load(Ordering::Acquire) && !self.cancelled.load(Ordering::Acquire)
    }
}

pub(crate) fn active() -> bool {
    !EXITING.load(Ordering::Acquire)
        && CURRENT.with(|slot| slot.borrow().as_ref().is_none_or(|run| run.active()))
}

pub(crate) fn stop_all() {
    // Share the spawn lock: nothing may launch between the last Job being stopped and app.exit.
    let mut all = registry();
    EXITING.store(true, Ordering::Release);
    for entry in all.runs.values() {
        entry.run.cancelled.store(true, Ordering::Release);
        let _ = stop_job(&entry.run.job);
    }
    all.runs.clear();
    if let Some(job) = all.background.take() {
        let _ = stop_job(&job);
    }
}

pub(crate) fn spawn(command: &mut Command) -> io::Result<Child> {
    let mut all = registry();
    if !active() {
        return Err(io::ErrorKind::Interrupted.into());
    }
    let current = CURRENT.with(|slot| slot.borrow().clone());
    let job = if let Some(run) = &current {
        &run.job
    } else {
        if all.background.is_none() {
            all.background = Some(new_job()?);
        }
        all.background.as_ref().unwrap()
    };
    let mut child = command.spawn()?;
    if unsafe { AssignProcessToJobObject(job.as_raw_handle(), child.as_raw_handle()) } == 0 {
        let error = io::Error::last_os_error();
        // A very short worker might have exited before assignment; no child is left behind.
        if child.try_wait().ok().flatten().is_some() {
            return Ok(child);
        }
        let _ = child.kill();
        let _ = child.wait();
        return Err(error);
    }
    Ok(child)
}

pub(crate) fn output(command: &mut Command) -> io::Result<Output> {
    spawn(
        command
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped()),
    )?
    .wait_with_output()
}

pub(crate) fn status(command: &mut Command) -> io::Result<ExitStatus> {
    spawn(command)?.wait()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        os::windows::process::CommandExt,
        time::{Duration, Instant},
    };

    #[test]
    fn subtitle_child_test_sleeper() {
        if std::env::var_os("SHANDIAN_TEST_JOB_CHILD").is_some() {
            std::thread::sleep(Duration::from_secs(30));
        }
    }

    #[test]
    fn cancelling_local_run_stops_silent_children_and_rejects_new_work() {
        let token = prepare_local_subtitle_run().unwrap();
        let guard = RunGuard::claim(Some(token)).unwrap();
        let mut child = guard
            .scoped(|| {
                spawn(
                    Command::new(std::env::current_exe().unwrap())
                        .args([
                            "--exact",
                            "subtitle_jobs::tests::subtitle_child_test_sleeper",
                        ])
                        .env("SHANDIAN_TEST_JOB_CHILD", "1")
                        .creation_flags(0x0800_0000)
                        .stdin(Stdio::null())
                        .stdout(Stdio::null())
                        .stderr(Stdio::null()),
                )
            })
            .unwrap();
        assert!(child.try_wait().unwrap().is_none());
        assert!(cancel_local_subtitle_run(token).unwrap());
        assert!(!guard.active());
        let deadline = Instant::now() + Duration::from_secs(3);
        while child.try_wait().unwrap().is_none() {
            assert!(Instant::now() < deadline);
            std::thread::sleep(Duration::from_millis(20));
        }
        let error = guard
            .scoped(|| spawn(&mut Command::new("this-must-never-be-spawned")))
            .unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::Interrupted);
    }

    #[test]
    fn exercise_shutdown_in_separate_process() {
        if std::env::var_os("SHANDIAN_TEST_EXIT_CHILD").is_none() {
            return;
        }
        let guard = RunGuard::claim(None).unwrap();
        let mut launch = Command::new(std::env::current_exe().unwrap());
        launch
            .args([
                "--exact",
                "subtitle_jobs::tests::subtitle_child_test_sleeper",
            ])
            .env_remove("SHANDIAN_TEST_EXIT_CHILD")
            .env("SHANDIAN_TEST_JOB_CHILD", "1")
            .creation_flags(0x0800_0000)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        let mut shared = spawn(&mut launch).unwrap();
        let mut generation = guard.scoped(|| spawn(&mut launch)).unwrap();
        assert!(shared.try_wait().unwrap().is_none() && generation.try_wait().unwrap().is_none());
        stop_all();
        let deadline = Instant::now() + Duration::from_secs(3);
        while shared.try_wait().unwrap().is_none() || generation.try_wait().unwrap().is_none() {
            assert!(Instant::now() < deadline);
            std::thread::sleep(Duration::from_millis(20));
        }
        assert!(prepare_local_subtitle_run().is_err());
    }

    #[test]
    fn shutdown_stops_both_shared_and_individual_subtitle_workers() {
        let output = Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "subtitle_jobs::tests::exercise_shutdown_in_separate_process",
                "--nocapture",
            ])
            .env("SHANDIAN_TEST_EXIT_CHILD", "1")
            .creation_flags(0x0800_0000)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}\n{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
    }

    #[test]
    fn cancelling_before_claim_leaves_no_worker_to_start() {
        let token = prepare_local_subtitle_run().unwrap();
        assert!(cancel_local_subtitle_run(token).unwrap());
        assert!(RunGuard::claim(Some(token)).is_err());
    }
}
