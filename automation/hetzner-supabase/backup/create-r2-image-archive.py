#!/usr/bin/env python3
"""Stream the shared backend's R2 objects through tar -> existing age encryption.
Uses standard rclone, never changes a source object or writes plaintext files.
"""
import argparse,hashlib,io,json,os,shlex,subprocess,tarfile,time
from pathlib import Path
BUCKETS=('festapp-images','festapp-images-a','festapp-images-private','festapp-images-a-private')
ASSET_BUCKETS=('festapp-images','festapp-images-private')
CONFIG=Path('/etc/festapp-backup/images.env')

def archive_path(bucket,key):
 if bucket not in BUCKETS or any(part in ('', '.', '..') for part in key.split('/')) or '\\' in key:
  raise AssertionError('unsafe R2 object path')
 return bucket+'/'+key


class ObjectRead:
 def __init__(self, process, size):
  self.process = process
  self.size = size
  self.digest = hashlib.sha256()
  self.read_bytes = 0

 def __enter__(self):
  return self

 def read(self, length):
  data = self.process.stdout.read(length)
  self.digest.update(data)
  self.read_bytes += len(data)
  return data

 def finish(self):
  if self.process.stdout.read(1) or self.process.wait() != 0 or self.read_bytes != self.size:
   raise AssertionError('R2 object changed size during backup or could not be read')
  return self.digest.hexdigest()

 def __exit__(self, *_):
  self.process.stdout.close()
  if self.process.poll() is None:
   self.process.terminate()
   self.process.wait()


def write_archive(inventories,fetch,stream,*,asset_format=False,base=None,index_out=None):
 """Write a full inventory and only the payloads needed for this archive."""
 if base is not None and (not asset_format or base['index']['version'] != 2
                          or base['index']['format'] != 'festapp-assets'
                          or base['index']['buckets'] != list(ASSET_BUCKETS)):
  raise AssertionError('differential backup requires a canonical full base')
 base_objects = {}
 if base is not None:
  for obj in base['index']['objects']:
   path = archive_path(obj['bucket'],obj['key'])
   if path in base_objects:
    raise AssertionError('duplicate object in base inventory')
   base_objects[path] = (obj['size'],obj['sha256'])
 count=0;total=0;stored=0;index=[]
 with tarfile.open(fileobj=stream,mode='w|',format=tarfile.PAX_FORMAT) as archive:
  selected=ASSET_BUCKETS if asset_format else BUCKETS
  assert set(inventories)==set(selected),'archive inventory must cover exactly the selected topology'
  for bucket in selected:
   seen=set()
   for obj in inventories[bucket]:
    key=obj['Path'];name=archive_path(bucket,key);assert name not in seen;seen.add(name)
    size=int(obj['Size']);assert size>=0
    member=tarfile.TarInfo(name);member.size=size;member.mode=0o600;member.mtime=int(time.time())
    if base is None or name not in base_objects or size != base_objects[name][0]:
     with ObjectRead(fetch(bucket,key),size) as reader:
      archive.addfile(member,reader)
      digest=reader.finish()
     stored+=1
    else:
     with ObjectRead(fetch(bucket,key),size) as reader:
      if size <= 4*1024*1024:
       data=reader.read(size)
      else:
       data=None
       for _ in iter(lambda: reader.read(1024*1024),b''):
        if reader.read_bytes > size:
         raise AssertionError('R2 object grew during backup')
      digest=reader.finish()
     if digest != base_objects[name][1]:
      if data is not None:
       archive.addfile(member,io.BytesIO(data))
      else:
       with ObjectRead(fetch(bucket,key),size) as reader:
        archive.addfile(member,reader)
        if digest != reader.finish():
         raise AssertionError('R2 object changed between verification and capture')
      stored+=1
    index.append({'bucket':bucket,'key':key,'size':size,'sha256':digest,'source_metadata':obj})
    count+=1;total+=size
  manifest={'version':2,'format':'festapp-assets','buckets':list(ASSET_BUCKETS),'objects':index} if asset_format else {'version':1,'objects':index}
  if base is not None:
   manifest.update(version=3,base_prefix=base['base_prefix'],base_asset_sha256=base['base_asset_sha256'])
  body=json.dumps(manifest,separators=(',',':')).encode()
  member=tarfile.TarInfo('.r2-objects.json');member.size=len(body);member.mode=0o600
  archive.addfile(member,io.BytesIO(body))
 if index_out is not None:
  with index_out.open('xb') as saved:
   saved.write(body)
 return {'objects':count,'stored_objects':stored,'bytes':total,'buckets':list(selected),'archive_version':manifest['version']}

def main():
 p=argparse.ArgumentParser();p.add_argument('--output',type=Path,required=True);p.add_argument('--asset-format',action='store_true')
 p.add_argument('--base-cache',type=Path);p.add_argument('--index-out',type=Path);a=p.parse_args()
 if (a.base_cache or a.index_out) and not a.asset_format:
  p.error('weekly options require the canonical asset format')
 if a.base_cache and a.index_out:
  p.error('only a full archive can save a base index')
 base=None
 if a.base_cache:
  if a.base_cache.stat().st_uid!=0 or a.base_cache.stat().st_mode&0o077:
   p.error('base cache must be accessible only to root')
  base=json.loads(a.base_cache.read_bytes())
 assert os.geteuid()==0 and os.uname().nodename.split('.')[0]=='festapp-supabase-rehearsal-01'
 assert CONFIG.stat().st_uid==0 and CONFIG.stat().st_mode&0o777==0o600
 assert not a.output.exists() and a.output.name=='r2-images.tar.age'
 recipient=os.environ['AGE_RECIPIENT'];assert recipient.startswith('age1')
 values={line.split('=',1)[0]:shlex.split(line.split('=',1)[1])[0] for line in CONFIG.read_text().splitlines() if line and not line.startswith('#') and '=' in line}
 assert set(values)=={'R2_SOURCE_ACCESS_KEY_ID','R2_SOURCE_SECRET_ACCESS_KEY','R2_SOURCE_ENDPOINT'}
 assert values['R2_SOURCE_ENDPOINT']=='https://84b32318ac235bf6738bdf1c8caa0795.r2.cloudflarestorage.com'
 env=os.environ.copy()
 for key,value in {'TYPE':'s3','PROVIDER':'Cloudflare','ACCESS_KEY_ID':values['R2_SOURCE_ACCESS_KEY_ID'],'SECRET_ACCESS_KEY':values['R2_SOURCE_SECRET_ACCESS_KEY'],'ENDPOINT':values['R2_SOURCE_ENDPOINT'],'NO_CHECK_BUCKET':'true'}.items():env['RCLONE_CONFIG_IMAGES_'+key]=value
 os.umask(0o077);inventories={}
 for bucket in (ASSET_BUCKETS if a.asset_format else BUCKETS):
  inventories[bucket]=json.loads(subprocess.check_output(['rclone','--config','/dev/null','lsjson','--recursive','--files-only','--metadata','images:'+bucket],env=env,stderr=subprocess.DEVNULL))
 def fetch(bucket,key):return subprocess.Popen(['rclone','--config','/dev/null','cat','images:'+bucket+'/'+key],env=env,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL)
 with subprocess.Popen(['age','-r',recipient,'-o',str(a.output)],stdin=subprocess.PIPE,stderr=subprocess.DEVNULL) as age:
  try:
   result=write_archive(inventories,fetch,age.stdin,asset_format=a.asset_format,base=base,index_out=a.index_out);age.stdin.close();assert age.wait()==0
  except Exception:
   age.stdin.close();age.terminate();age.wait();raise RuntimeError('R2 archive failed; no source changes or plaintext files') from None
 print(json.dumps({'encrypted_r2_image_archive':True,**result}))

if __name__=='__main__':main()
