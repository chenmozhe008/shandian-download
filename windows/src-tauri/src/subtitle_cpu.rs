//! CPU and memory admission shared by native subtitle jobs and local language models.
use std::sync::{Condvar, Mutex, OnceLock};
use std::time::Duration;

const MAX_WHISPER_WORKERS: usize = 8;
const GIB: u64 = 1024 * 1024 * 1024;

#[derive(Debug, Clone, Copy)]
pub(crate) struct Plan {
    pub(crate) workers: usize,
    pub(crate) threads: usize,
}

impl Plan {
    fn for_hardware(physical: usize, logical: usize) -> Self {
        let logical = logical.max(1);
        let cores = physical.clamp(1, logical);
        // Hardware threads contribute less than physical cores; leave at least
        // a quarter of the effective threads available to the desktop.
        let effective = logical.min(cores + cores / 3);
        let budget = effective.saturating_sub(effective.div_ceil(4).max(2)).max(1);
        let workers = match cores {
            0..=7 => 1,
            8..=11 => 2,
            12..=19 => 3,
            _ => (budget / 4).clamp(4, MAX_WHISPER_WORKERS),
        };
        Self { workers, threads: (budget / workers).clamp(1, 4) }
    }

    pub(crate) fn encoding_threads(self) -> usize {
        // FFmpeg runs filter and codec stages together. Leave room for the
        // single-threaded decode/filter/audio stages in each admitted job.
        self.threads.saturating_sub(1).max(1)
    }
}

pub(crate) fn plan() -> Plan {
    static PLAN: OnceLock<Plan> = OnceLock::new();
    *PLAN.get_or_init(|| {
        let available = std::thread::available_parallelism().map(usize::from).unwrap_or(1);
        let cores = physical_cores().unwrap_or((available / 2).max(1)).min(available);
        Plan::for_hardware(cores, available)
    })
}

fn memory_workers(total: u64, available_ram: u64, available_commit: u64) -> usize {
    // Reserve RAM for Windows and other apps. Charge each admitted native
    // job for its model or media buffers even before its child starts.
    let reserve = (total / 8).clamp(2 * GIB, 8 * GIB);
    (available_ram.min(available_commit).saturating_sub(reserve) / GIB)
        .min(MAX_WHISPER_WORKERS as u64) as usize
}

fn current_memory_workers() -> usize {
    use windows_sys::Win32::System::SystemInformation::{GlobalMemoryStatusEx, MEMORYSTATUSEX};
    let mut state = MEMORYSTATUSEX { dwLength: std::mem::size_of::<MEMORYSTATUSEX>() as u32, ..Default::default() };
    // If Windows cannot provide a sample, avoid launching a batch blind.
    if unsafe { GlobalMemoryStatusEx(&mut state) } == 0 { return 1; }
    // ullAvailPageFile is a conservative lower bound on available system commit.
    memory_workers(state.ullTotalPhys, state.ullAvailPhys, state.ullAvailPageFile)
}

fn physical_cores() -> Option<usize> {
    use std::ptr::null_mut;
    use windows_sys::Win32::System::SystemInformation::{
        GetLogicalProcessorInformationEx, RelationProcessorCore,
    };
    let mut len = 0u32;
    // The first call asks Windows for the number of bytes in the variable-sized records.
    unsafe { GetLogicalProcessorInformationEx(RelationProcessorCore, null_mut(), &mut len); }
    if !(8..=1_048_576).contains(&len) { return None; }
    let mut aligned = vec![0u64; (len as usize).div_ceil(8)];
    if unsafe {
        GetLogicalProcessorInformationEx(RelationProcessorCore, aligned.as_mut_ptr().cast(), &mut len)
    } == 0 || (len as usize) > aligned.len() * 8 { return None; }
    // The aligned allocation lives throughout this read; Windows reports the populated length.
    let bytes = unsafe { std::slice::from_raw_parts(aligned.as_ptr().cast::<u8>(), len as usize) };
    let mut records = bytes;
    let mut count = 0;
    while !records.is_empty() {
        let header = records.get(..8)?;
        let relation = i32::from_le_bytes(header[..4].try_into().ok()?);
        let size = u32::from_le_bytes(header[4..8].try_into().ok()?) as usize;
        if relation != RelationProcessorCore || size < 8 { return None; }
        records = records.get(size..)?;
        count += 1;
    }
    (count != 0).then_some(count)
}

struct Slots {
    state: Mutex<State>,
    changed: Condvar,
    memory_limit: fn() -> usize,
}

struct State {
    native: usize,
    local_ai: bool,
    ai_waiting: usize,
}

#[derive(Clone, Copy)]
enum Work { Native(usize), LocalAi }

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum WaitReason { Busy, Memory }

impl Slots {
    const fn new(memory_limit: fn() -> usize) -> Self {
        Self {
            state: Mutex::new(State { native: 0, local_ai: false, ai_waiting: 0 }),
            changed: Condvar::new(),
            memory_limit,
        }
    }

    fn take(&self, work: Work, mut waiting: impl FnMut(WaitReason)) -> Permit<'_> {
        self.take_while(work, None, &mut waiting).expect("an unconditional admission cannot be cancelled")
    }

    fn take_while(
        &self, work: Work, active: Option<&dyn Fn() -> bool>, mut waiting: impl FnMut(WaitReason),
    ) -> Option<Permit<'_>> {
        let mut state = self.state.lock().unwrap_or_else(|error| error.into_inner());
        if matches!(work, Work::LocalAi) { state.ai_waiting += 1; }
        let occupied = |s: &State| match work {
            Work::Native(max) => s.local_ai || s.ai_waiting != 0 || s.native >= max,
            Work::LocalAi => s.local_ai || s.native != 0,
        };
        let under_memory_pressure = |s: &State| {
            matches!(work, Work::Native(_)) && s.native >= (self.memory_limit)()
        };
        let mut last_reason = None;
        loop {
            if let Some(active) = active {
                // Cancellation can inspect the video task store. Do not call it while
                // holding the CPU budget lock.
                drop(state);
                let keep_waiting = active();
                state = self.state.lock().unwrap_or_else(|error| error.into_inner());
                if !keep_waiting {
                    if matches!(work, Work::LocalAi) {
                        state.ai_waiting -= 1;
                        self.changed.notify_all();
                    }
                    return None;
                }
            }
            let reason = if occupied(&state) {
                WaitReason::Busy
            } else if under_memory_pressure(&state) {
                WaitReason::Memory
            } else {
                break;
            };
            if last_reason != Some(reason) {
                // Report transitions outside the state lock, then recheck to avoid losing a wakeup.
                last_reason = Some(reason);
                drop(state);
                waiting(reason);
                state = self.state.lock().unwrap_or_else(|error| error.into_inner());
                continue;
            }
            state = match reason {
                _ if active.is_some() => self.changed.wait_timeout(state, Duration::from_millis(500))
                    .unwrap_or_else(|error| error.into_inner()).0,
                WaitReason::Busy => self.changed.wait(state).unwrap_or_else(|error| error.into_inner()),
                // A foreground app may free RAM without any of our workers finishing.
                WaitReason::Memory => self.changed.wait_timeout(state, Duration::from_secs(2))
                    .unwrap_or_else(|error| error.into_inner()).0,
            };
        }
        match work {
            Work::Native(_) => state.native += 1,
            Work::LocalAi => { state.ai_waiting -= 1; state.local_ai = true; }
        }
        Some(Permit { slots: self, work })
    }
}

pub(crate) struct Permit<'a> { slots: &'a Slots, work: Work }

impl Drop for Permit<'_> {
    fn drop(&mut self) {
        let mut state = self.slots.state.lock().unwrap_or_else(|error| error.into_inner());
        match self.work {
            Work::Native(_) => state.native -= 1,
            Work::LocalAi => state.local_ai = false,
        }
        self.slots.changed.notify_all();
    }
}

static SLOTS: Slots = Slots::new(current_memory_workers);

pub(crate) fn transcription(waiting: impl FnMut(WaitReason)) -> Permit<'static> {
    SLOTS.take(Work::Native(plan().workers), waiting)
}

pub(crate) fn native_while(
    active: &dyn Fn() -> bool, waiting: impl FnMut(WaitReason),
) -> Option<Permit<'static>> {
    SLOTS.take_while(Work::Native(plan().workers), Some(active), waiting)
}

pub(crate) fn local_ai_while(active: &dyn Fn() -> bool, waiting: impl FnOnce()) -> Option<Permit<'static>> {
    let mut waiting = Some(waiting);
    SLOTS.take_while(Work::LocalAi, Some(active), |_| { if let Some(report) = waiting.take() { report(); } })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc;

    #[test]
    fn cpu_profiles_reserve_capacity_for_the_desktop() {
        for (physical, logical, workers, threads) in [
            (1,1,1,1), (4,4,1,2), (6,6,1,4), (8,8,2,3), (12,12,3,3), (16,16,3,4),
            (24,24,4,4), (24,32,6,4), (32,64,7,4), (64,128,8,4), (24,4,1,2),
        ] {
            let actual = Plan::for_hardware(physical, logical);
            assert_eq!((actual.workers, actual.threads), (workers, threads));
            assert!(actual.workers * actual.threads <= logical);
            assert!((1..=actual.threads).contains(&actual.encoding_threads()));
        }
        let live = plan();
        println!("host: {:?} physical cores; hardware offers {} x {}; current memory slots: {}",
            physical_cores(), live.workers, live.threads, current_memory_workers());
    }

    #[test]
    fn memory_pressure_can_pause_every_new_job_and_recovers_without_a_worker_exit() {
        use std::sync::atomic::{AtomicUsize, Ordering::SeqCst};
        assert_eq!(memory_workers(8 * GIB, 2 * GIB, 12 * GIB), 0);
        assert_eq!(memory_workers(8 * GIB, 3 * GIB, 12 * GIB), 1);
        assert_eq!(memory_workers(32 * GIB, 20 * GIB, 4 * GIB), 0);
        assert_eq!(memory_workers(32 * GIB, 9 * GIB, 12 * GIB), 5);
        assert_eq!(memory_workers(128 * GIB, 90 * GIB, 120 * GIB), MAX_WHISPER_WORKERS);

        static LIMIT: AtomicUsize = AtomicUsize::new(0);
        let slots = Slots::new(|| LIMIT.load(SeqCst));
        let (reason_tx, reason_rx) = mpsc::channel();
        let (opened_tx, opened_rx) = mpsc::channel();
        std::thread::scope(|scope| {
            scope.spawn(|| {
                let _next = slots.take(Work::Native(6), |reason| { let _ = reason_tx.send(reason); });
                let _ = opened_tx.send(());
            });
            let reason = reason_rx.recv_timeout(Duration::from_secs(2));
            let blocked = matches!(opened_rx.try_recv(), Err(mpsc::TryRecvError::Empty));
            LIMIT.store(1, SeqCst);
            assert_eq!(reason.unwrap(), WaitReason::Memory);
            assert!(blocked);
            assert!(opened_rx.recv_timeout(Duration::from_secs(4)).is_ok());
        });
    }

    #[test]
    fn one_memory_slot_is_reserved_before_the_child_is_visible_to_windows() {
        // Windows reports the same CPU/RAM sample to both starts.
        let slots = Slots::new(|| memory_workers(16 * GIB, 3 * GIB, 8 * GIB));
        let starting = slots.take(Work::Native(6), |_| panic!("first start should have a slot"));
        let (waiting_tx, waiting_rx) = mpsc::channel();
        let (opened_tx, opened_rx) = mpsc::channel();
        std::thread::scope(|scope| {
            scope.spawn(|| {
                let _next = slots.take(Work::Native(6), |why| { let _ = waiting_tx.send(why); });
                let _ = opened_tx.send(());
            });
            let reason = waiting_rx.recv_timeout(Duration::from_secs(2));
            let blocked = matches!(opened_rx.try_recv(), Err(mpsc::TryRecvError::Empty));
            // Simulate the first child failing to start: its claimed slot is released.
            drop(starting);
            assert_eq!(reason.unwrap(), WaitReason::Memory);
            assert!(blocked);
            assert!(opened_rx.recv_timeout(Duration::from_secs(2)).is_ok());
        });
    }

    #[test]
    fn queued_native_job_can_cancel_without_taking_a_slot() {
        use std::sync::atomic::{AtomicBool, Ordering::SeqCst};
        let slots = Slots::new(|| MAX_WHISPER_WORKERS);
        let model = slots.take(Work::LocalAi, |_| {});
        let active = AtomicBool::new(true);
        let (waiting_tx, waiting_rx) = mpsc::channel();
        let (cancelled_tx, cancelled_rx) = mpsc::channel();
        std::thread::scope(|scope| {
            scope.spawn(|| {
                let admitted = slots.take_while(Work::Native(2), Some(&|| active.load(SeqCst)),
                    |reason| { let _ = waiting_tx.send(reason); });
                let _ = cancelled_tx.send(admitted.is_none());
            });
            let reason = waiting_rx.recv_timeout(Duration::from_secs(2));
            active.store(false, SeqCst);
            let cancelled = cancelled_rx.recv_timeout(Duration::from_secs(2));
            drop(model);
            assert_eq!(reason.unwrap(), WaitReason::Busy);
            assert!(cancelled.unwrap());
        });
    }

    #[test]
    fn cancelling_a_queued_model_releases_its_priority_over_other_jobs() {
        use std::sync::atomic::{AtomicBool, Ordering::SeqCst};
        let slots = Slots::new(|| MAX_WHISPER_WORKERS);
        let whisper = slots.take(Work::Native(2), |_| {});
        let active = AtomicBool::new(true);
        let (waiting_tx, waiting_rx) = mpsc::channel();
        std::thread::scope(|scope| {
            let work = scope.spawn(|| slots.take_while(Work::LocalAi, Some(&|| active.load(SeqCst)),
                |why| { let _ = waiting_tx.send(why); }).is_none());
            assert_eq!(waiting_rx.recv_timeout(Duration::from_secs(2)).unwrap(), WaitReason::Busy);
            active.store(false, SeqCst);
            assert!(work.join().unwrap());
        });
        assert_eq!(slots.state.lock().unwrap().ai_waiting, 0);
        let _second = slots.take(Work::Native(2), |_| panic!("cancelled model still blocks native work"));
        drop(whisper);
    }

    #[test]
    fn multiple_transcribes_but_model_waits_without_starvation() {
        let slots = Slots::new(|| MAX_WHISPER_WORKERS);
        let a = slots.take(Work::Native(2), |_| panic!("first Whisper must enter"));
        let b = slots.take(Work::Native(2), |_| panic!("second Whisper must enter"));
        let (waiting_tx, waiting_rx) = mpsc::channel();
        let (next_tx, next_rx) = mpsc::channel();
        let (model_tx, model_rx) = mpsc::channel();
        let (release_tx, release_rx) = mpsc::channel();
        let (third_tx, third_rx) = mpsc::channel();
        std::thread::scope(|scope| {
            let state = &slots;
            scope.spawn(move || {
                let _model = state.take(Work::LocalAi, |_| { let _ = waiting_tx.send(()); });
                let _ = model_tx.send(());
                let _ = release_rx.recv_timeout(Duration::from_secs(3));
            });
            let model_waited = waiting_rx.recv_timeout(Duration::from_secs(2)).is_ok();
            drop(a);
            scope.spawn(move || {
                let _whisper = state.take(Work::Native(2), |_| { let _ = next_tx.send(()); });
                let _ = third_tx.send(());
            });
            let third_waited = next_rx.recv_timeout(Duration::from_secs(2)).is_ok();
            let third_is_queued = matches!(third_rx.try_recv(), Err(mpsc::TryRecvError::Empty));
            drop(b);
            let model_started = model_rx.recv_timeout(Duration::from_secs(2)).is_ok();
            let still_queued = matches!(third_rx.try_recv(), Err(mpsc::TryRecvError::Empty));
            let _ = release_tx.send(());
            assert!(model_waited && third_waited && third_is_queued && model_started && still_queued);
            assert!(third_rx.recv_timeout(Duration::from_secs(2)).is_ok());
        });
    }
}
