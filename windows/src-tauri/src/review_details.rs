use crate::polish::{Line, ReviewReason};
use serde::{Serialize, Deserialize};
use std::{fs, io::Write, path::{Path, PathBuf}, sync::Mutex};

static REVIEW_WRITE: Mutex<()> = Mutex::new(());

#[derive(Serialize, Deserialize)]
pub(crate) struct ReviewCue {
    pub number: usize,
    pub initial: Line,
    pub source: String,
    pub before: Vec<String>,
    pub after: Vec<String>,
    pub reason: ReviewReason,
}

#[derive(Serialize, Deserialize)]
pub(crate) struct PendingReview {
    pub language: String,
    pub terms: String,
    pub cues: Vec<ReviewCue>,
}

#[derive(Serialize, Deserialize)]
struct ReviewFile {
    output: PathBuf,
    pending: PendingReview,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct ReviewRow {
    number: usize,
    start_ms: u64,
    end_ms: u64,
    source: String,
    zh: String,
    en: String,
    reason: ReviewReason,
}

fn visible_rows(pending: &PendingReview) -> Vec<ReviewRow> {
    pending.cues.iter().map(|cue| ReviewRow {
        number: cue.number, start_ms: cue.initial.start, end_ms: cue.initial.end,
        source: cue.source.clone(), zh: cue.initial.zh.clone(), en: cue.initial.en.clone(), reason: cue.reason,
    }).collect()
}

fn receipt_path(local: &Path, key: &str) -> Result<PathBuf, String> {
    if key.len() != 32 || !key.bytes().all(|c| c.is_ascii_hexdigit()) {
        return Err("无法识别复审记录".into());
    }
    Ok(local.join("subtitle-review").join(format!("{key}.json")))
}

pub(crate) fn save(local: &Path, output: &Path, pending: PendingReview) -> Result<String, String> {
    let key = format!("{:032x}", rand::random::<u128>());
    let file = receipt_path(local, &key)?;
    let result = (|| -> std::io::Result<()> {
        fs::create_dir_all(file.parent().unwrap())?;
        let data = serde_json::to_vec(&ReviewFile { output:output.to_owned(), pending }).map_err(std::io::Error::other)?;
        let mut writer = fs::OpenOptions::new().write(true).create_new(true).open(&file)?;
        if let Err(e) = writer.write_all(&data) {
            drop(writer);
            let _ = fs::remove_file(&file);
            return Err(e);
        }
        Ok(())
    })();
    result.map(|_| key).map_err(|_| "未能保存本机复审详情".into())
}

fn load(local: &Path, key: &str, output: &Path) -> Result<ReviewFile, String> {
    let raw = fs::read(receipt_path(local, key)?).map_err(|_| "找不到本机保存的复审详情")?;
    let record: ReviewFile = serde_json::from_slice(&raw).map_err(|_| "复审记录无法读取")?;
    if record.output != output { return Err("复审记录与当前字幕文件不匹配".into()); }
    Ok(record)
}

pub(crate) fn details(local: &Path, key: &str, output: &Path) -> Result<Vec<ReviewRow>, String> {
    Ok(visible_rows(&load(local,key,output)?.pending))
}

pub(crate) fn discard(local: &Path, key: &str, output: &Path) -> Result<(), String> {
    load(local,key,output)?;
    fs::remove_file(receipt_path(local,key)?).map_err(|_| "未能移除旧复审记录".into())
}

fn display(language: &str, line: &Line, source: &str) -> (String,String) {
    use crate::polish::review_same_text;
    match language {
        "en" => (line.en.clone(),String::new()),
        "en-zh" => (line.en.clone(),line.zh.clone()),
        "original-zh" | "original-en" | "zh-original" | "en-original" => {
            let translated=if matches!(language,"original-en"|"en-original"){&line.en}else{&line.zh};
            if review_same_text(translated,source){return (if language.starts_with("original-"){source.into()}else{translated.clone()},String::new());}
            if language.starts_with("original-"){(source.into(),translated.clone())} else {(translated.clone(),source.into())}
        }
        _ => (line.zh.clone(),line.en.clone())
    }
}

fn event(line: &str) -> Option<(&str,&str,u64,u64,bool)> {
    if !line.trim_start().to_ascii_lowercase().starts_with("dialogue:"){ return None; }
    let mut parts = line.splitn(10,',');
    let head: Vec<_> = parts.by_ref().take(9).collect();
    let body = parts.next()?;
    let (start,end) = (crate::engine::ts_ms(head[1])?,crate::engine::ts_ms(head[2])?);
    Some((&line[..line.len()-body.len()],body,start,end,head[3].trim()=="Box"))
}

fn matching_event(row: &str, shown: &(String,String), line: &Line) -> bool {
    let Some((_,body,start,end,_))=event(row) else{return false;};
    let (first,second)=body.split_once("\\N").unwrap_or((body,""));
    start==line.start/10*10 && end==line.end/10*10
        && crate::engine::strip_tags(first).trim()==crate::engine::strip_tags(&shown.0).trim()
        && crate::engine::strip_tags(second).trim()==crate::engine::strip_tags(&shown.1).trim()
}

fn patch_event(row: &str, next: &(String,String), secondary_tag: &str) -> String {
    let (body_and_head,eol) = row.strip_suffix("\r\n").map(|s|(s,"\r\n"))
        .or_else(||row.strip_suffix('\n').map(|s|(s,"\n"))).unwrap_or((row,""));
    let (header,body,..)=event(body_and_head).unwrap();
    let (a,b)=body.split_once("\\N").unwrap_or((body,""));
    let tag=crate::polish::review_style_tag;
    let mut result=format!("{header}{}{}",tag(a),next.0);
    if !next.1.is_empty() {
        let secondary = if b.is_empty() { secondary_tag.to_string() } else {tag(b)};
        result.push_str(&format!("\\N{secondary}{}",next.1));
    }
    result.push_str(eol);
    result
}

fn retry_ass(text: &str, pending: &mut PendingReview, number: Option<usize>, mut retry: impl FnMut(&ReviewCue) -> Result<Line,ReviewReason>) -> (String,usize) {
    // Keep all original header, styles, line endings, untouched cues, and times.
    let source: Vec<_> = text.split_inclusive('\n').collect();
    let main: Vec<_> = source.iter().enumerate().filter_map(|(i,l)| event(l).filter(|e| !e.4).map(|_|i)).collect();
    let secondary_tag = main.iter().find_map(|&i| event(source[i])?.1.split_once("\\N")
        .map(|(_,b)| crate::polish::review_style_tag(b))).unwrap_or_default();
    let mut patches=std::collections::HashMap::new();
    let mut passed=0;
    let mut visited=0;
    let mut request_failed=false;
    let language=&pending.language;
    pending.cues.retain_mut(|cue| {
        if request_failed || visited >= 24 || number.is_some_and(|i| i!=cue.number) { return true; }
        visited+=1;
        let shown=display(language,&cue.initial,&cue.source);
        let Some(&row)=cue.number.checked_sub(1).and_then(|i| main.get(i)) else {
            cue.reason=ReviewReason::FileChanged;return true;
        };
        if !matching_event(source[row],&shown,&cue.initial) {
            cue.reason=ReviewReason::FileChanged;return true;
        }
        let revised=match retry(cue) {
            Ok(line)=>line,
            Err(reason)=>{cue.reason=reason;request_failed=reason==ReviewReason::Request;return true;},
        };
        let next=display(language,&revised,&cue.source);
        if next!=shown {
            patches.insert(row,patch_event(source[row],&next,&secondary_tag));
            if row>0 && event(source[row-1]).is_some_and(|e| e.4) && matching_event(source[row-1],&shown,&cue.initial) {
                patches.insert(row-1,patch_event(source[row-1],&next,&secondary_tag));
            }
        }
        passed+=1;
        false
    });
    let result=source.into_iter().enumerate().map(|(i,row)| patches.remove(&i).unwrap_or_else(||row.into())).collect::<Vec<_>>().concat();
    (result,passed)
}

#[derive(Serialize)]
pub(crate) struct ReviewRetryResult {
    key: Option<String>,
    passed: usize,
    rows: Vec<ReviewRow>,
}

pub(crate) fn retry(local:&Path, key:&str, output:&Path, preferred:&str, number:Option<usize>) -> Result<ReviewRetryResult,String> {
    let _guard=REVIEW_WRITE.try_lock().map_err(|_| "已有复审正在进行")?;
    let mut record=load(local,key,output)?;
    if !output.extension().is_some_and(|e| e.eq_ignore_ascii_case("ass")) {
        return Err("只能复审已保存的 ASS 字幕".into());
    }
    crate::video_files::regular(output).map_err(|_| "找不到原字幕，未改动文件")?;
    let initial=fs::read_to_string(output).map_err(|_| "无法读取原字幕")?;
    let model=crate::subtitle_ai::model(local,preferred).ok_or("当前 AI 字幕服务不可用，请检查设置")?;
    let c=crate::polish::review_client(&model)?;
    let _lane=crate::polish::subtitle_model_lane(&model,||{})?;
    let title=output.file_stem().and_then(|s|s.to_str()).unwrap_or_default();
    let (zh,en)=match record.pending.language.as_str() {
        "zh-en"|"en-zh" => (true,true),
        "zh"|"zh-original"|"original-zh" => (true,false),
        "en"|"en-original"|"original-en" => (false,true),
        _=>return Err("无法识别复审字幕的语言组合".into()),
    };
    let terms=record.pending.terms.clone();
    let (updated,passed)=retry_ass(&initial,&mut record.pending,number,|cue| {
        crate::polish::retry_review_cue(&c,&model,title,&terms,cue,zh,en)
    });
    finish(local,key,output,&initial,&updated,passed,record.pending)
}

fn human_translation(language:&str, line:&Line, zh:Option<&str>, en:Option<&str>) -> Result<Line,String> {
    let (use_zh,use_en)=match language {
        "zh-en"|"en-zh"=>(true,true),
        "zh"|"zh-original"|"original-zh"=>(true,false),
        "en"|"en-original"|"original-en"=>(false,true),
        _=>return Err("无法识别这句字幕的语言组合".into()),
    };
    let one_line=|value:Option<&str>| -> Result<String,String> {
        let text=value.unwrap_or_default().trim();
        if text.is_empty() { return Err("译文不能为空".into()); }
        if text.chars().count()>4000 { return Err("这句译文太长".into()); }
        if text.chars().any(|ch| ch.is_control() || matches!(ch,'\u{2028}'|'\u{2029}')) ||
            ["\\N","\\n","\\h","{\\","-->"].iter().any(|tag| text.contains(tag)) {
            return Err("请填写单行纯文本，不要加入字幕控制符或时间码".into());
        }
        Ok(text.into())
    };
    Ok(Line{
        zh: if use_zh {one_line(zh)?} else {line.zh.clone()},
        en: if use_en {one_line(en)?} else {line.en.clone()},
        ..line.clone()
    })
}

pub(crate) fn edit(local:&Path,key:&str,output:&Path,number:usize,zh:Option<&str>,en:Option<&str>) -> Result<ReviewRetryResult,String> {
    let _guard=REVIEW_WRITE.try_lock().map_err(|_| "已有字幕复审或校正在进行")?;
    let mut record=load(local,key,output)?;
    crate::video_files::regular(output).map_err(|_| "找不到原字幕，未改动文件")?;
    let initial=fs::read_to_string(output).map_err(|_| "无法读取原字幕")?;
    let cue=record.pending.cues.iter().find(|cue|cue.number==number).ok_or("这句已不在待复审列表里")?;
    let corrected=human_translation(&record.pending.language,&cue.initial,zh,en)?;
    let (updated,passed)=retry_ass(&initial,&mut record.pending,Some(number),|_| Ok(corrected.clone()));
    if passed==0 { return Err("这一句已被外部修改，未覆盖现有字幕".into()); }
    finish(local,key,output,&initial,&updated,passed,record.pending)
}

fn finish(local:&Path,key:&str,output:&Path,initial:&str,updated:&str,passed:usize,pending:PendingReview) -> Result<ReviewRetryResult,String> {
    // Prepare the new details first. A failure in either save leaves the previous result usable.
    let rows=visible_rows(&pending);
    let next=if rows.is_empty(){None}else{Some(save(local,output,pending)?)};
    if updated!=initial {
        if let Err(e)=replace_ass(output,initial,updated) {
            if let Some(key)=&next { let _=discard(local,key,output); }
            return Err(e);
        }
    }
    let _=discard(local,key,output);
    Ok(ReviewRetryResult{key:next,passed,rows})
}

fn replace_ass(output:&Path, initial:&str, updated:&str) -> Result<(),String> {
    let temp=output.with_file_name(format!(".sd-review-{:016x}.tmp",rand::random::<u64>()));
    let mut file=fs::OpenOptions::new().write(true).create_new(true).open(&temp)
        .map_err(|_| "无法准备复审后的字幕，原字幕未改动")?;
    let written=file.write_all(updated.as_bytes()).and_then(|_|file.sync_all());
    drop(file);
    let result=written.map_err(|_|"无法写入复审结果").and_then(|_|{
        if fs::read_to_string(output).ok().as_deref()!=Some(initial) { return Err("字幕已被修改，未覆盖现有文件"); }
        use windows_sys::Win32::Storage::FileSystem::{MOVEFILE_REPLACE_EXISTING,MOVEFILE_WRITE_THROUGH};
        crate::baidu::move_file(&temp,output,MOVEFILE_REPLACE_EXISTING|MOVEFILE_WRITE_THROUGH).map_err(|_|"无法保存复审结果，原字幕未改动")
    });
    if result.is_err() { let _=fs::remove_file(&temp); }
    result.map_err(str::to_owned)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn review_manual_edit_requires_plain_text_but_does_not_call_a_model() {
        let prev=Line{start:101,end:2900,zh:"示例".into(),en:"Example".into()};
        let corrected=human_translation("zh-en",&prev,Some("译文内容"),Some("Edited line")).unwrap();
        assert_eq!((corrected.zh.as_str(),corrected.en.as_str(),corrected.start,corrected.end),
            ("译文内容","Edited line",prev.start,prev.end));
        // The user may intentionally retain the original-language cue.
        assert_eq!(human_translation("zh",&prev,Some("The original may be kept"),None).unwrap().zh,"The original may be kept");
        for invalid in ["","two\nlines","{\\b0}style","00:00:03 --> 00:00:04"] {
            assert!(human_translation("zh",&prev,Some(invalid),None).is_err());
        }
    }

    #[test]
    fn review_retry_never_replaces_a_concurrently_changed_subtitle() {
        let folder=std::env::temp_dir().join(format!("shandian-review-test-{:016x}",rand::random::<u64>()));
        fs::create_dir(&folder).unwrap();
        let sub=folder.join("fixture.ass");
        fs::write(&sub,"user edit").unwrap();
        assert!(replace_ass(&sub,"old source","reviewed").is_err());
        assert_eq!(fs::read_to_string(&sub).unwrap(),"user edit");
        assert_eq!(fs::read_dir(&folder).unwrap().count(),1);
        replace_ass(&sub,"user edit","reviewed").unwrap();
        assert_eq!(fs::read_to_string(&sub).unwrap(),"reviewed");
        fs::remove_file(sub).unwrap();
        fs::remove_dir(folder).unwrap();
    }

    #[test]
    fn review_retry_preserves_rest_styling_and_only_passed_cues() {
        let text="Header\r\nDialogue: 0,0:00:01.00,0:00:02.00,Box,,0,0,0,,{\\b1}初译\\N{\\fs12}Hello\r\nDialogue: 1,0:00:01.00,0:00:02.00,Default,,0,0,0,,{\\b1}初译\\N{\\fs12}Hello\r\nDialogue: 0,0:00:03.00,0:00:04.00,Default,,0,0,0,,不用改\\NKeep\r\n";
        let mut pending=PendingReview{language:"zh-en".into(),terms:String::new(),cues:vec![ReviewCue{
            number:1,initial:Line{start:1001,end:2000,zh:"初译".into(),en:"Hello".into()},source:"Hello".into(),
            before:vec![],after:vec![],reason:ReviewReason::EmptyTranslation
        }, ReviewCue{
            number:2,initial:Line{start:3000,end:4000,zh:"不用改".into(),en:"Keep".into()},source:"Keep".into(),
            before:vec![],after:vec![],reason:ReviewReason::WrongField
        }]};
        let (now,count)=retry_ass(text,&mut pending,Some(1),|row|{
            assert_eq!(row.number,1);Ok(Line{zh:"你好".into(),..row.initial.clone()})
        });
        assert_eq!(count,1);
        assert_eq!(now,text.replace("初译","你好"));
        assert_eq!(pending.cues.len(),1);
        let replaced=now.replace("不用改","用户手改");
        let (again,count)=retry_ass(&replaced,&mut pending,None,|_|panic!("must not call AI on edited cue"));
        assert_eq!((again,count),(replaced,0));
        assert_eq!(pending.cues[0].reason,ReviewReason::FileChanged);
    }
}
