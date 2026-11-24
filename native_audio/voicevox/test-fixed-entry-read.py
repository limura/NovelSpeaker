from pathlib import Path
import argparse,zipfile,io,struct,subprocess,os,json
p=argparse.ArgumentParser();p.add_argument('source',type=Path);p.add_argument('output',type=Path);a=p.parse_args();out=a.output.resolve();(out/'src').mkdir(parents=True,exist_ok=True)
s=(a.source/'crates/voicevox_core/src/core/voice_model.rs').read_text();start=s.index('    async fn read_file(');end=s.index('\n    }',start)+6;fn=s[start:end].replace('async fn read_file(&mut self, index: usize)','async fn read_file<R: AsyncBufRead + AsyncSeek + Unpin>(zip: &mut async_zip::base::read::seek::ZipFileReader<R>, index: usize)').replace('self.reader_with_entry','zip.reader_with_entry')
for name,compression,size,delta,crc in [('stored',0,4096,0,False),('deflated',8,4096,0,False),('empty',0,0,0,False),('declared_long',0,1000,1,False),('declared_short',0,1000,-1,False),('bad_crc',0,1000,0,True)]:
 b=io.BytesIO()
 with zipfile.ZipFile(b,'w',compression=compression) as z:z.writestr('x.bin',bytes([7])*size)
 data=bytearray(b.getvalue());c=data.index(b'PK\x01\x02')
 if delta:struct.pack_into('<I',data,22,size+delta);struct.pack_into('<I',data,c+24,size+delta)
 if crc:struct.pack_into('<I',data,14,0);struct.pack_into('<I',data,c+16,0)
 (out/(name+'.zip')).write_bytes(data)
(out/'Cargo.toml').write_text('[package]\nname="fixed-entry-read-fixture"\nversion="0.1.0"\nedition="2024"\n[dependencies]\nanyhow="=1.0.99"\nfutures-lite="=2.3.0"\nasync_zip={version="=0.0.16",features=["deflate"]}\n')
rust=r'''
use anyhow::Context as _;
use futures_lite::{future::block_on,io::{AsyncRead,AsyncBufRead,AsyncSeek,AsyncReadExt,Cursor}};
use std::{alloc::{GlobalAlloc,Layout,System},sync::{Arc,atomic::{AtomicBool,AtomicUsize,Ordering}},pin::Pin,task::{Context,Poll,ready},io::{Error,ErrorKind,SeekFrom}};
static ONLY_REALLOC:AtomicBool=AtomicBool::new(false);static FAIL:AtomicUsize=AtomicUsize::new(0);static HITS:AtomicUsize=AtomicUsize::new(0);
struct A;fn denied(n:usize,realloc:bool)->bool{if ONLY_REALLOC.load(Ordering::Relaxed)&&!realloc{return false}if n!=0&&n==FAIL.load(Ordering::Relaxed){HITS.fetch_add(1,Ordering::Relaxed);true}else{false}}
unsafe impl GlobalAlloc for A {unsafe fn alloc(&self,l:Layout)->*mut u8{if denied(l.size(),false){std::ptr::null_mut()}else{unsafe{System.alloc(l)}}}unsafe fn dealloc(&self,p:*mut u8,l:Layout){unsafe{System.dealloc(p,l)}}unsafe fn realloc(&self,p:*mut u8,l:Layout,n:usize)->*mut u8{if denied(n,true){std::ptr::null_mut()}else{unsafe{System.realloc(p,l,n)}}}}
#[global_allocator]static ALLOC:A=A;
struct Failing {inner:Cursor<Vec<u8>>,armed:Arc<AtomicBool>,at:usize}
impl AsyncBufRead for Failing {
 fn poll_fill_buf(self:Pin<&mut Self>,_:&mut Context<'_>)->Poll<std::io::Result<&[u8]>>{let s=self.get_mut();let p=s.inner.position() as usize;if s.armed.load(Ordering::Relaxed)&&p>=s.at{return Poll::Ready(Err(Error::new(ErrorKind::Other,"injected near EOF")))}let max=if s.armed.load(Ordering::Relaxed){s.at}else{s.inner.get_ref().len()};let end=if s.armed.load(Ordering::Relaxed){(p+32).min(max).min(s.inner.get_ref().len())}else{s.inner.get_ref().len()};Poll::Ready(Ok(&s.inner.get_ref()[p..end]))}
 fn consume(self:Pin<&mut Self>,n:usize){let s=self.get_mut();s.inner.set_position(s.inner.position()+n as u64)}
}
impl AsyncRead for Failing {fn poll_read(mut self:Pin<&mut Self>,cx:&mut Context<'_>,out:&mut[u8])->Poll<std::io::Result<usize>>{let data=ready!(self.as_mut().poll_fill_buf(cx))?;let n=data.len().min(out.len());out[..n].copy_from_slice(&data[..n]);self.consume(n);Poll::Ready(Ok(n))}}
impl AsyncSeek for Failing{fn poll_seek(self:Pin<&mut Self>,cx:&mut Context<'_>,p:SeekFrom)->Poll<std::io::Result<u64>>{Pin::new(&mut self.get_mut().inner).poll_seek(cx,p)}}
'''
rust+=fn+ r'''
fn main(){let root=std::path::PathBuf::from(std::env::args().nth(1).unwrap());block_on(async{
 for (name,size,valid) in [("stored",4096,true),("deflated",4096,true),("empty",0,true),("declared_long",1000,false),("declared_short",1000,false),("bad_crc",1000,false)]{
 let mut zip=async_zip::base::read::seek::ZipFileReader::new(Cursor::new(std::fs::read(root.join(format!("{name}.zip"))).unwrap())).await.unwrap();
 let r=read_file(&mut zip,0).await;if valid{let data=r.unwrap();assert_eq!(data.len(),size);assert!(data.iter().all(|b|*b==7));assert_eq!(data.capacity(),size);}else{let error=r.unwrap_err();println!("REJECT {name}: {error}");}
 println!("PASS {name}");}
 let mut zip=async_zip::base::read::seek::ZipFileReader::new(Cursor::new(std::fs::read(root.join("stored.zip")).unwrap())).await.unwrap();
 FAIL.store(4096,Ordering::Relaxed);assert!(read_file(&mut zip,0).await.is_err());FAIL.store(0,Ordering::Relaxed);assert_eq!(HITS.load(Ordering::Relaxed),1);assert_eq!(read_file(&mut zip,0).await.unwrap().len(),4096);println!("PASS initial_allocation_failure_retry");
 HITS.store(0,Ordering::Relaxed);ONLY_REALLOC.store(true,Ordering::Relaxed);FAIL.store(8192,Ordering::Relaxed);assert_eq!(read_file(&mut zip,0).await.unwrap().len(),4096);FAIL.store(0,Ordering::Relaxed);assert_eq!(HITS.load(Ordering::Relaxed),0);ONLY_REALLOC.store(false,Ordering::Relaxed);println!("PASS no_EOF_growth_allocation");
 let armed=Arc::new(AtomicBool::new(false));let input=Failing{inner:Cursor::new(std::fs::read(root.join("stored.zip")).unwrap()),armed:armed.clone(),at:35+4096-1};
 let mut zip=async_zip::base::read::seek::ZipFileReader::new(input).await.unwrap();armed.store(true,Ordering::Relaxed);assert!(read_file(&mut zip,0).await.is_err());armed.store(false,Ordering::Relaxed);assert_eq!(read_file(&mut zip,0).await.unwrap().len(),4096);println!("PASS near_EOF_IO_failure_retry");
});}
'''
(out/'src/main.rs').write_text(rust)
result=subprocess.run(['cargo','+1.96.0','run','--offline','--manifest-path',str(out/'Cargo.toml'),'--',str(out)],capture_output=True,text=True)
(out/'result.log').write_text(result.stdout+result.stderr);print(result.stdout);print(result.stderr[-2000:] if result.returncode else '')
assert result.returncode==0
assert result.stdout.count('PASS ')==9
(out/'result.json').write_text(json.dumps({'passed':9,'actual_product_read_file_extracted':True,'real_OOM':False},indent=2)+'\n')
