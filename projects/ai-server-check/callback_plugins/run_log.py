# ! Ansible 실행 시작·끝 시각을 logs/ansible_runs.log 에 한 줄씩 남긴다. (플레이북·ad-hoc 공통)
# @ compare.py 가 대상 서버의 SSH 접속을 이 실행 구간과 대조한다.
# * ansible log_path 는 ad-hoc 의 시작 시각을 남기지 않아 쓰지 않는다.
import os
import time

from ansible.plugins.callback import CallbackBase

LOG = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), 'logs', 'ansible_runs.log')


class CallbackModule(CallbackBase):
    CALLBACK_VERSION = 2.0
    CALLBACK_TYPE = 'aggregate'
    CALLBACK_NAME = 'run_log'
    CALLBACK_NEEDS_ENABLED = True

    def __init__(self):
        super().__init__()
        self.started = False

    def _write(self, kind):
        try:
            os.makedirs(os.path.dirname(LOG), mode=0o700, exist_ok=True)
            with open(LOG, 'a') as f:
                f.write(f"{time.strftime('%Y-%m-%dT%H:%M:%S%z')} {os.getpid()} {kind}\n")
        except OSError:
            pass

    def _start(self):
        if not self.started:
            self.started = True
            self._write('start')

    def v2_playbook_on_start(self, playbook):
        self._start()

    def v2_playbook_on_play_start(self, play):
        self._start()

    def v2_playbook_on_stats(self, stats):
        self._write('end')
