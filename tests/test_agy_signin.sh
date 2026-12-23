#!/bin/bash
. "$(dirname "$0")/lib.sh"
export AGY_TEST_HOME="$(mktmp)" AGY_TEST_ROOT="$RK_TEST_ROOT"
python3 -B - <<'PY'
import json, os, pathlib, subprocess, sys, time, unittest
P=pathlib.Path(os.environ['AGY_TEST_HOME']); ROOT=pathlib.Path(os.environ['AGY_TEST_ROOT']); BIN=ROOT/'plugins/routing-kit/bin'
SIGNED='Gemini (agy) is not signed in: run `agy` once and sign in, then retry'
NETWORK='could not check the Gemini sign-in (no answer from Google): retry later'
class Signin(unittest.TestCase):
 def setUp(self):
  self.p=P/self._testMethodName; self.p.mkdir(); (self.p/'bin').mkdir(); self.k=self.p/'kit'; self.k.mkdir()
  (self.k/'profile.json').write_text('{"version":1,"claude_plan":"none","codex":"none","gemini":"pro","jules":false,"kimi":false,"glm":false,"paseo":false}')
  self.count=self.p/'calls'
  self.env=dict(os.environ,HOME=str(self.p),ROUTING_KIT_HOME=str(self.k),KIT_AGY_BIN=str(self.p/'bin/agy'),PATH=str(self.p/'bin')+':/usr/bin:/bin',CALLS=str(self.count))
  for key in ('KIT_AGY_QUOTA_REFRESH','KIT_AGY_MODELS_REFRESH'): self.env.pop(key,None)
  fake=self.p/'bin/agy'; fake.write_text('''#!/bin/bash
printf '%s\\n' "$*" >> "$CALLS"
if [ "$1 $2" = 'login --status' ]; then
 pwd -P >> "$CALLS.cwd"
 case "${STATUS:-ok}" in out) echo "Error: not signed in; run 'agy login' to sign in" >&2; exit 1;; old) echo 'Error: unknown command "login" for "agy"' >&2; exit 1;; crash) exit 2;; keychain) echo 'Error: keychain unavailable' >&2; exit 1;; escaped) /usr/bin/python3 -c 'import os,time; os.setsid(); time.sleep(20)' & sleep 20;; network) echo 'Error: could not verify saved credentials: offline' >&2; exit 1;; slow) (sleep 22; touch "$HOME/leaked") & wait;; esac
 exit 0
fi
if [ "$1" = models ]; then
 [ "${MODELS_SLOW:-}" != 1 ] || { (sleep 32; touch "$HOME/leaked") & wait; }
 echo 'gemini-test Model'; exit 0
fi
if [ "${!#}" = /quota ]; then echo '{"command":{"data":{"groups":[]}}}'; exit 0; fi
printf '{"status":"SUCCESS","response":"done"}\\n'
exit "${BUILD_EXIT:-0}"
'''); fake.chmod(0o755)
  self.repo=self.p/'repo'; self.repo.mkdir()
  for args in (['init','-q'],['-c','user.name=test','-c','user.email=you@example.com','commit','--allow-empty','-qm','initial']): subprocess.run(['git','-C',str(self.repo)]+args,check=True,capture_output=True)
  self.brief=self.p/'brief'; self.brief.write_text('Reply done')
 def run_kit(self,name,*args,**env):
  return subprocess.run([str(BIN/name),*args],env=dict(self.env,**env),capture_output=True,text=True,timeout=80)
 def calls(self): return self.count.read_text().splitlines() if self.count.exists() else []
 def build(self,**env): return self.run_kit('kit-gemini-build','--repo',str(self.repo),'--brief',str(self.brief),'--name','check','--model','stub',**env)
 def test_no_token_file_is_not_signed_out(self):
  # agy keeps the sign-in in the system keyring; its token file is only a fallback and may be missing or stale (0.5.4 judged by it).
  r=self.build(); self.assertEqual(r.returncode,0,r.stderr); self.assertFalse((self.p/'.gemini').exists())
 def test_status_gate(self):
  for status,code,msg in [('out',3,SIGNED),('network',4,NETWORK),('old',4,NETWORK),('crash',4,NETWORK),('keychain',4,NETWORK)]:
   self.count.unlink(missing_ok=True); r=self.build(STATUS=status)
   self.assertEqual((r.returncode,r.stderr.strip()),(code,msg)); self.assertEqual(self.calls(),['login --status']); self.assertFalse((self.k/'runs').exists())
 def test_a_helper_that_left_the_group_cannot_hold_the_check(self):
  # it still holds the output pipe after the group was killed
  code='import sys; sys.path.insert(0,sys.argv[1]); import agy_signin; print(agy_signin.state(timeout=1))'
  start=time.monotonic(); r=subprocess.run([sys.executable,'-c',code,str(ROOT/'plugins/routing-kit/lib')],env=dict(self.env,STATUS='escaped'),stdout=subprocess.PIPE,text=True,timeout=60)
  self.assertEqual(r.stdout.strip(),'unknown'); self.assertLess(time.monotonic()-start,12)
 def test_status_probe_runs_from_home(self):
  r=subprocess.run([str(BIN/'kit-gemini-build'),'--repo',str(self.repo),'--brief',str(self.brief),'--name','check','--model','stub'],env=self.env,cwd=self.repo,capture_output=True,text=True,timeout=80); self.assertEqual(r.returncode,0,r.stderr)
  cwds=self.p.joinpath('calls.cwd').read_text().split(); self.assertTrue(cwds); self.assertEqual({os.path.realpath(c) for c in cwds},{os.path.realpath(self.p)})
 def test_reads_start_nothing(self):
  for args in [(),('--json',)]: self.assertEqual(self.run_kit('kit-quota',*args).returncode,0)
  self.assertEqual(self.calls(),[])
 def test_manual_refresh_gates(self):
  for name,args in [('kit-quota',('--refresh','gemini')),('kit-quota',('--json','--refresh','gemini')),('kit-models-available',('--refresh','gemini'))]:
   self.count.unlink(missing_ok=True); r=self.run_kit(name,*args,STATUS='out'); self.assertEqual((r.returncode,r.stderr.strip()),(3,SIGNED)); self.assertEqual(self.calls(),['login --status'])
  self.count.unlink(); r=self.run_kit('kit-quota','--json',KIT_AGY_QUOTA_REFRESH='1',STATUS='out'); self.assertEqual((r.returncode,r.stderr),(0,'')); self.assertEqual(self.calls(),['login --status'])
 def test_manual_fetch_ignores_marks(self):
  for i in range(2):
   (self.k/'agy-quota.failed').touch(); r=self.run_kit('kit-quota','--refresh','gemini','--json'); self.assertEqual(r.returncode,0,r.stderr)
  self.assertEqual(self.calls(),['login --status','--output-format json --print-timeout 30s -p /quota']*2)
  self.count.unlink(); r=self.run_kit('kit-models-available','--refresh','gemini'); self.assertEqual(r.returncode,0,r.stderr); self.assertEqual(self.calls(),['login --status','models']); self.assertEqual(r.stdout.strip(),'gemini-test')
 def test_build_refresh_and_throttle(self):
  r=self.build(); self.assertEqual(r.returncode,0,r.stderr)
  self.assertTrue((self.k/'agy-quota.json').exists()); self.assertEqual((self.k/'cache/agy-models.txt').read_text().strip(),'gemini-test')
  calls=self.calls(); self.assertEqual(calls[0],'login --status'); self.assertEqual(calls.count('models'),1); self.assertEqual(calls.count('login --status'),3)
  r=self.build(); self.assertEqual(r.returncode,0,r.stderr); self.assertEqual(self.calls().count('models'),1)
  os.utime(self.k/'cache/agy-refresh.stamp',(1,1)); r=self.build(); self.assertEqual(r.returncode,0,r.stderr); self.assertEqual(self.calls().count('models'),2)
 def test_failed_build_does_not_refresh(self):
  r=self.build(BUILD_EXIT='1'); self.assertEqual(r.returncode,4); self.assertEqual(len(self.calls()),2); self.assertFalse((self.k/'agy-quota.json').exists())
 def test_status_timeout_kills_group(self):
  r=self.build(STATUS='slow'); self.assertEqual((r.returncode,r.stderr.strip()),(4,NETWORK)); self.assertEqual(self.calls(),['login --status']); time.sleep(3); self.assertFalse((self.p/'leaked').exists())
 def test_models_timeout_keeps_cache(self):
  (self.k/'cache').mkdir(); (self.k/'cache/agy-models.txt').write_text('old-model\n')
  r=self.run_kit('kit-models-available','--refresh','gemini',MODELS_SLOW='1'); self.assertEqual(r.stdout.strip(),'old-model'); time.sleep(3); self.assertFalse((self.p/'leaked').exists())
unittest.main()
PY
