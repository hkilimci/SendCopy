//! Portable clipboard representations in a bounded V2 file.
use crate::{Error, Result};
use serde::{Deserialize, Serialize};
use std::{collections::HashSet, fs::{self, File, OpenOptions}, io::{Read, Write}, path::{Path, PathBuf}};
const MAGIC: &[u8;8]=b"SCCLIP01";
const PART:usize=16*1024*1024;
const TOTAL:usize=32*1024*1024;
#[derive(Clone,Debug,Serialize,Deserialize)]
pub struct ClipboardPart {pub format:String,pub path:PathBuf}
fn err(s:&str)->Error{Error::Invalid(s.into())}
fn name(id:u8)->Option<&'static str>{match id{1=>Some("text"),2=>Some("rtf"),3=>Some("html"),4=>Some("png"),_=>None}}
fn valid(id:u8,b:&[u8])->Result<()>{
    if b.is_empty()||b.len()>PART{return Err(err("invalid clipboard part size"))}
    if matches!(id,1|3)&&std::str::from_utf8(b).is_err(){return Err(err("invalid UTF-8"))}
    if id==4&&!b.starts_with(b"\x89PNG\r\n\x1a\n"){return Err(err("invalid PNG signature"))}
    Ok(())
}
fn read(path:&Path,max:usize)->Result<Vec<u8>>{
    if !fs::symlink_metadata(path)?.is_file(){return Err(err("not a regular file"))}
    let f=File::open(path)?;if f.metadata()?.len()>max as u64{return Err(err("clipboard too large"))}
    let mut b=Vec::new();f.take(max as u64+1).read_to_end(&mut b)?;
    if b.len()>max{return Err(err("clipboard too large"))}Ok(b)
}
fn write(path:&Path,b:&[u8])->Result<()>{
    let mut f=OpenOptions::new().create_new(true).write(true).open(path)?;
    if let Err(e)=f.write_all(b).and_then(|_|f.sync_all()){drop(f);let _=fs::remove_file(path);return Err(e.into())}Ok(())
}
pub fn pack(parts:&[ClipboardPart],dest:&Path)->Result<()>{
    if parts.is_empty()||parts.len()>4{return Err(err("invalid clipboard count"))}
    let mut buf=MAGIC.to_vec();buf.push(parts.len() as u8);let mut seen=HashSet::new();let mut total=0;
    for p in parts{
        let id=(1..=4).find(|&id|name(id)==Some(p.format.as_str())).ok_or_else(||err("unknown format"))?;
        if !seen.insert(id){return Err(err("duplicate format"))}
        let b=read(&p.path,PART)?;valid(id,&b)?;total+=b.len();
        if total>TOTAL{return Err(err("clipboard too large"))}
        buf.push(id);buf.extend_from_slice(&(b.len()as u32).to_be_bytes());buf.extend_from_slice(&b);
    }write(dest,&buf)
}
pub fn unpack(src:&Path,dir:&Path)->Result<Vec<ClipboardPart>>{
    if !fs::symlink_metadata(dir)?.is_dir(){return Err(err("invalid output directory"))}
    let b=read(src,TOTAL+29)?;
    if b.len()<9||&b[..8]!=MAGIC||b[8]==0||b[8]>4{return Err(err("invalid clipboard header"))}
    let(mut pos,mut total)=(9usize,0usize);let mut seen=HashSet::new();let mut parsed=Vec::new();
    for _ in 0..b[8]{
        if b.len()-pos<5{return Err(err("truncated header"))}
        let id=b[pos];let format=name(id).ok_or_else(||err("unknown format"))?;
        if !seen.insert(id){return Err(err("duplicate format"))}
        let n=u32::from_be_bytes(b[pos+1..pos+5].try_into().unwrap())as usize;pos+=5;
        if n>PART||n>b.len()-pos{return Err(err("invalid part length"))}
        let data=&b[pos..pos+n];valid(id,data)?;pos+=n;total+=n;if total>TOTAL{return Err(err("clipboard too large"))}
        parsed.push((format,data));
    }
    if pos!=b.len(){return Err(err("trailing data"))}
    let mut out:Vec<ClipboardPart>=Vec::new();
    for(format,data)in parsed{
        let path=dir.join(format);
        if let Err(e)=write(&path,data){for p in &out{let _=fs::remove_file(&p.path);}return Err(e)}
        out.push(ClipboardPart{format:format.into(),path});
    }Ok(out)
}
#[cfg(test)]
mod tests{
    use super::*;
    #[test]fn roundtrip_no_overwrite(){
        let d=tempfile::tempdir().unwrap();let source=d.path().join("source");fs::write(&source,"Hello ✓").unwrap();
        let png=d.path().join("image");fs::write(&png,b"\x89PNG\r\n\x1a\nimage").unwrap();
        let bundle=d.path().join("bundle");let out=d.path().join("out");fs::create_dir(&out).unwrap();
        let parts=[ClipboardPart{format:"text".into(),path:source},ClipboardPart{format:"png".into(),path:png}];
        pack(&parts,&bundle).unwrap();assert!(pack(&parts,&bundle).is_err());
        let got=unpack(&bundle,&out).unwrap();assert_eq!(got.len(),2);assert_eq!(fs::read(&got[0].path).unwrap(),"Hello ✓".as_bytes());
        assert!(unpack(&bundle,&out).is_err());assert!(got[0].path.exists());
    }
    #[test]fn malformed_bundle(){let d=tempfile::tempdir().unwrap();let f=d.path().join("input");let out=d.path().join("out");fs::create_dir(&out).unwrap();
        for bytes in [b"SCCLIP01\x01\x01\xff\xff\xff\xff".as_slice(),b"SCCLIP01\x01\x05\x00\x00\x00\x01a".as_slice(),b"SCCLIP01\x01\x01\x00\x00\x00\x01ab".as_slice()]{fs::write(&f,bytes).unwrap();assert!(unpack(&f,&out).is_err());assert_eq!(fs::read_dir(&out).unwrap().count(),0)}
    }
}
