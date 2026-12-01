"""Exercise a restored 1.0.13 queue and its actual AppKit/WebKit controls."""
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import subprocess
import sys
from threading import Thread

import pytest

ROOT = Path(__file__).resolve().parents[1]
FIXTURE = ROOT / 'tests/fixtures/team_connection'


@pytest.mark.skipif(sys.platform != 'darwin', reason='native WebKit member window')
def test_signed_out_member_can_resume_first_message_once(tmp_path):
    class Handler(SimpleHTTPRequestHandler):
        def do_GET(self):
            if self.path.startswith("/c/"):
                self.path = "/index.html"
            super().do_GET()

        def log_message(self, *args):
            pass

    with ThreadingHTTPServer(('127.0.0.1', 0), partial(Handler, directory=FIXTURE)) as server:
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            mac = ROOT / 'packaging/macos'
            launcher = (mac / 'TianmaLauncher.swift').read_text().split('// The only child runtime', 1)[0]
            # The fixture serves the official UI cases from its own loopback origin.
            # Keep the real host check in probe.swift and add this test server only.
            guard = 'service.scheme == "https", service.host == "chatgpt.com",'
            section, start, rest = launcher.partition('static func provisionalChatGPTPage')
            assert start and guard in rest
            fixture_origin = f'(service.absoluteString == "http://127.0.0.1:{server.server_port}/" || (service.scheme == "https" && service.host == "chatgpt.com")),'
            launcher = section + start + rest.replace(guard, fixture_origin, 1)
            parts = [launcher]
            for name in ('CodexAttachments','CodexTelemetry','NativeCodex','TeamReport','TeamRun',
                         'TeamConversation','TeamArtifacts','TeamWorkspace','TeamChatWorkspace',
                         'IntegratedWorkbench','PairedWorkflow'):
                source = (mac / (name + '.swift')).read_text()
                if name == 'TeamRun':
                    original = '"ChatGPT": "https://chatgpt.com/"'
                    assert source.count(original) == 1
                    source = source.replace(original, f'"ChatGPT": "http://127.0.0.1:{server.server_port}/"')
                if name == 'TeamWorkspace':
                    # Exercise a confirmed send beyond the routing grace period
                    # without waiting 90 seconds for each native fixture.
                    original = 'webConversationGrace: TimeInterval = 90'
                    assert source.count(original) == 1
                    source = source.replace(original, 'webConversationGrace: TimeInterval = 6')
                    source = source.replace('draftPreparationGrace: TimeInterval = 45', 'draftPreparationGrace: TimeInterval = 4')
                parts.append(source)
            parts.append((FIXTURE / 'probe.swift').read_text())
            main = tmp_path / 'main.swift'
            main.write_text('\n'.join(parts))
            binary = tmp_path / 'connection-test'
            subprocess.run(['xcrun','swiftc','-swift-version','5','-module-cache-path',
                            str(tmp_path/'cache'),str(main),'-o',str(binary)],check=True,timeout=180)
            for case in ('completedRoomDraft', 'otherRoomDraft', 'accountSwitchZH', 'accountSwitchNested', 'accountSwitchLooseText', 'quotedAssistantRetry', 'accountSwitchEN', 'quotedSwitch', 'foreignSwitch', 'legacyEscapedEcho', 'alteredEscapedEcho', 'simultaneousRooms', 'sharedLogin', 'lateReply', 'growingFragments', 'invalidReply', 'growingRenderedReply', 'resume', 'stop', 'uncertain', 'retained', 'retainedWindow', 'manual', 'missing', 'richText', 'prepareError', 'slowDraft',
                         'timeoutBoundary', 'manifest', 'delayedRoute', 'delayedEcho', 'foldedEcho', 'foldedMismatch',
                         'multiround', 'coldComposer', 'mismatch', 'firstHistory', 'pendingHistory', 'leaveUnknown', 'unreportedPin'):
                result = subprocess.run([str(binary),str(tmp_path/case),str(ROOT/'static_cockpit'),case],
                                        env=os.environ,capture_output=True,text=True,timeout=75)
                assert result.returncode == 0, case + ': ' + result.stdout + result.stderr
                print(result.stdout.strip())
        finally:
            server.shutdown()
            thread.join()
