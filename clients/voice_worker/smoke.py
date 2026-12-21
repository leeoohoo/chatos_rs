"""Offline end-to-end exercise. Supply a consented 3–15s reference and ffmpeg."""
from base64 import b64encode, b64decode
from pathlib import Path
import json, os, signal, subprocess, sys, uuid

def pcm(source, rate):
    return subprocess.check_output(['ffmpeg','-v','error','-i',source,'-ar',str(rate),'-ac','1','-f','f32le','-'])

def check(worker, models, reference, speech, listen_only=False):
    nonce = str(uuid.uuid4())
    proc = subprocess.Popen([worker,str(os.getpid())],stdin=subprocess.PIPE,stdout=subprocess.PIPE)
    def send(**fields):
        proc.stdin.write(json.dumps(fields).encode()+b'\n')
        proc.stdin.flush()
    def event():
        line = proc.stdout.readline()
        assert line, 'worker exited unexpectedly'
        result = json.loads(line)
        assert result['nonce'] == nonce
        return result
    try:
        send(version=1,nonce=nonce,directory=str(Path(models).resolve()),listen=True,
             reference='' if listen_only else b64encode(pcm(reference,48000)).decode())
        if not listen_only:
            e=event()
            assert e['kind']=='codes' and len(json.loads(e['value']))>=512
        assert event()['kind']=='ready'
        data=pcm(speech,16000)+bytes(64000)
        for start in range(0,len(data),4096):
            send(kind='audio',id=0,value=b64encode(data[start:start+4096]).decode())
        heard=False
        while True:
            e=event()
            if e['kind']=='onset':heard=True
            if e['kind']=='final':
                assert heard and e['value']
                print('Speech and endpoint detected',len(e['value']),flush=True)
                break
        if not listen_only:
            for number in [1,2]:
                send(kind='speak',id=number,value='好的，我先检查登录模块。')
                output=bytearray()
                while True:
                    e=event()
                    if e['id']!=number:continue
                    if e['kind']=='end':break
                    assert e['kind']=='pcm',e['kind']
                    output.extend(b64decode(e['value']))
                    if number==1:
                        send(kind='stop')
                        break
            assert len(output)>48000 and any(output)
            print('Interrupted and resynthesized',len(output)//4,'PCM samples')
        send(kind='close')
        assert proc.wait(timeout=10)==0
    finally:
        if proc.poll() is None:proc.kill()
        proc.wait()

if __name__=='__main__':
    signal.alarm(90)
    check(*sys.argv[1:])
