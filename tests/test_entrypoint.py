"""Run the real entrypoint against an isolated filesystem and local SCM fixture."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import unittest

SOURCE = Path(__file__).resolve().parents[1] / 'ai-workspace' / 'entrypoint.sh'


class EntrypointTest(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(prefix='prodhub-workspace-test-')
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        self.workspace = self.root / 'workspace'
        self.workspace.mkdir()
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        self.stub('id', '#!/bin/sh\necho 1001\n')
        self.stub('sleep', '#!/bin/sh\nprintf ready > "$WORKSPACE_TEST_ROOT/started"\n')
        self.stub('opencode', '#!/bin/sh\nif [ "$1" = "--version" ]; then echo fixture; else '
                  'test "${OPENAI_API_KEY:-}" = manual-fixture && echo manual || echo no-provider-key; fi\n')
        self.script = self.root / 'entrypoint.sh'
        self.script.write_text(SOURCE.read_text().replace('/workspace', str(self.workspace)))
        self.env = dict(os.environ)
        # Do not inherit developer credentials into the test process.
        for key in list(self.env):
            if key.endswith('_API_KEY') or key.startswith('AI_'):
                self.env.pop(key)
        self.env.update(PATH=str(self.bin) + os.pathsep + os.environ['PATH'],
                        XDG_CONFIG_HOME=str(self.workspace / '.config'),
                        WORKSPACE_TEST_ROOT=str(self.root), PORT='30000',
                        PRODHUB_AUTOSTART_OPENCODE='false')

    def stub(self, name, text):
        target = self.bin / name
        target.write_text(text)
        target.chmod(0o755)

    def boot(self):
        result = subprocess.run(['sh', str(self.script)], env=self.env, text=True,
                                capture_output=True, timeout=15)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.root / 'started').exists())
        self.assertNotIn('legacy-fixture-secret', result.stdout + result.stderr)
        return result

    def test_standalone_starts_without_gateway_identity_or_credentials(self):
        self.stub('python', '#!/bin/sh\necho unexpected-credential-fetch >&2\nexit 99\n')
        result = self.boot()
        self.assertIn('Standalone AI workspace ready', result.stdout)
        self.assertNotIn('unexpected-credential-fetch', result.stderr)
        self.assertFalse((self.workspace / '.ai-env').exists())

    def test_legacy_managed_keys_are_removed_and_manual_project_config_survives(self):
        (self.workspace / '.ai-env').write_text('OPENAI_API_KEY=legacy-fixture-secret\n')
        repository = self.workspace / 'repository'
        repository.mkdir()
        (repository / '.env').write_text('OPENAI_API_KEY=manual-fixture\n')
        (repository / 'user-code.txt').write_text('keep my work')
        self.boot()
        self.assertFalse((self.workspace / '.ai-env').exists())
        self.assertEqual((repository / 'user-code.txt').read_text(), 'keep my work')
        wrapper = self.workspace / '.opencode' / 'bin' / 'opencode'
        result = subprocess.run(['sh', str(wrapper)], env=self.env, text=True,
                                capture_output=True, timeout=5)
        self.assertEqual(result.stdout.strip(), 'manual')
        terminal = self.workspace / '.opencode' / 'bin' / 'prodhub-ai-terminal'
        self.assertNotIn('.ai-env', terminal.read_text())
        self.assertNotIn('.ai-env', wrapper.read_text())

    def test_legacy_cache_symlink_removal_does_not_modify_its_target(self):
        target = self.root / 'user-owned.env'
        target.write_text('preserve this file')
        (self.workspace / '.ai-env').symlink_to(target)
        self.boot()
        self.assertEqual(target.read_text(), 'preserve this file')
        self.assertFalse((self.workspace / '.ai-env').is_symlink())

    def managed_gateway(self, status=200):
        owner=self
        owner.gateway_status=status
        owner.gateway_requests=[]
        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                owner.gateway_requests.append(self.path)
                if self.path != '/v1/models' or self.headers.get('Authorization') != 'Bearer '+('workspace-fixture-'*4):
                    self.send_response(401); self.end_headers(); return
                self.send_response(owner.gateway_status);self.end_headers()
                self.wfile.write(json.dumps({'data':[{'id':'approved/model','context_window':131072,'max_output_tokens':8192}]}).encode())
            def log_message(self,*args): pass
        server=ThreadingHTTPServer(('127.0.0.1',0),Handler)
        threading.Thread(target=server.serve_forever,daemon=True).start()
        self.addCleanup(server.server_close);self.addCleanup(server.shutdown)
        self.stub('python', '#!/bin/sh\nexec '+sys.executable+' "$@"\n')
        self.env.update(AI_GATEWAY_REQUIRED='true',AI_GATEWAY_BASE_URL='http://127.0.0.1:'+str(server.server_port)+'/v1',AI_GATEWAY_TOKEN='workspace-fixture-'*4)

    def test_managed_assistant_uses_only_gateway_and_does_not_store_bearer_values(self):
        self.managed_gateway()
        self.boot()
        path=self.workspace/'.config'/'opencode'/'opencode.json'
        config=json.loads(path.read_text())
        self.assertEqual(['prodhub'],config['enabled_providers'])
        self.assertEqual('disabled',config['share'])
        self.assertEqual('prodhub/approved/model',config['model'])
        self.assertEqual('{env:AI_GATEWAY_TOKEN}',config['provider']['prodhub']['options']['apiKey'])
        self.assertNotIn(self.env['AI_GATEWAY_TOKEN'],path.read_text())
        self.stub('opencode', '#!/bin/sh\nif [ "$1" = "--version" ]; then echo fixture; else printf "%s" "$OPENCODE_CONFIG_CONTENT"; fi\n')
        wrapper=self.workspace/'.opencode'/'bin'/'opencode'
        result=subprocess.run(['sh',str(wrapper)],env=self.env,text=True,capture_output=True,timeout=10)
        self.assertEqual(0,result.returncode,result.stderr)
        self.assertEqual(['prodhub'],json.loads(result.stdout)['enabled_providers'])
        self.assertNotIn(self.env['AI_GATEWAY_TOKEN'],result.stdout+result.stderr)
        self.assertEqual(['/v1/models','/v1/models'],self.gateway_requests)

    def test_managed_outage_never_falls_back_to_a_direct_provider(self):
        self.managed_gateway(status=503)
        result=self.boot()
        self.assertIn('direct-provider fallback is disabled',result.stderr)
        config=json.loads((self.workspace/'.config'/'opencode'/'opencode.json').read_text())
        self.assertEqual(['prodhub'],config['enabled_providers'])
        self.assertEqual({},config['provider']['prodhub']['models'])
        wrapper=self.workspace/'.opencode'/'bin'/'opencode'
        result=subprocess.run(['sh',str(wrapper)],env=self.env,text=True,capture_output=True,timeout=10)
        self.assertNotEqual(0,result.returncode)
        self.assertNotIn('no-provider-key',result.stdout)
        self.assertNotIn(self.env['AI_GATEWAY_TOKEN'],result.stdout+result.stderr)

    def test_repository_startup_fetches_scm_only_and_needs_no_provider_key_file(self):
        requests = []
        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                requests.append(self.path)
                if self.path != '/credentialProvider/scm-workspace/scm-fixture':
                    self.send_error(503)
                    return
                payload = json.dumps({'response': {'credentialMetadata': json.dumps({
                    'github_token': 'scm-fixture-secret', 'github_owner': 'fixture-owner'})}}).encode()
                self.send_response(200)
                self.end_headers()
                self.wfile.write(payload)
            def log_message(self, *args):
                pass
        server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.stub('python', '#!/bin/sh\nexec ' + json.dumps(sys.executable) + ' "$@"\n')
        self.stub('git', '#!/bin/sh\nif [ "$1" != clone ]; then exit 1; fi\n'
                  'mkdir -p "$WORKSPACE_TEST_ROOT/workspace/repository"\n')
        self.env.update(AI_REPOSITORY='fixture-owner/repository', AI_REPO_BRANCH='main',
                        AI_PRODHUB_URL=f'http://127.0.0.1:{server.server_port}',
                        AI_USER_ID='user-fixture', AI_SCM_ID='scm-fixture')
        result = self.boot()
        self.assertEqual(requests, ['/credentialProvider/scm-workspace/scm-fixture'])
        self.assertIn('Repository ready', result.stdout)
        self.assertNotIn('scm-fixture-secret', result.stdout + result.stderr)
        self.assertFalse((self.workspace / '.ai-env').exists())
        self.assertFalse((self.workspace / '.scm-credential.json').exists())


if __name__ == '__main__':
    unittest.main()
