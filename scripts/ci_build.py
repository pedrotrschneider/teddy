"""Keep Android dependency throttling separate from actual build failures."""
from collections import deque
import re
import subprocess
import time


_MAVEN_RATE_LIMIT = re.compile(
    r"Could not (?:GET|HEAD) 'https://repo\.maven\.apache\.org/maven2/[^'\r\n]+'\."
    r"\s+Received status code 429 from server:"
)
_RETRY_DELAYS = (60, 120)


def run_android_build(args, *, sleep=time.sleep):
    """Stream every attempt; retry only a final Gradle Maven Central 429."""
    for attempt in range(len(_RETRY_DELAYS) + 1):
        failure = deque(maxlen=200)
        saw_gradle_failure = False
        with subprocess.Popen(
            args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            text=True, encoding='utf-8', errors='replace', bufsize=1,
        ) as process:
            for line in process.stdout:
                print(line, end='', flush=True)
                if 'FAILURE: Build failed with an exception.' in line:
                    # Flutter may already have retried Gradle internally. An
                    # earlier download error must not excuse a later code error.
                    failure.clear()
                    saw_gradle_failure = True
                failure.append(line)
            result = process.wait()
        if result == 0:
            return
        rate_limited = saw_gradle_failure and _MAVEN_RATE_LIMIT.search(''.join(failure))
        if result < 0 or not rate_limited or attempt == len(_RETRY_DELAYS):
            raise subprocess.CalledProcessError(result, args)
        delay = _RETRY_DELAYS[attempt]
        print(
            f'Android dependency download rate-limited by Maven Central; '
            f'waiting {delay}s before build attempt {attempt + 2}/3.',
            flush=True,
        )
        sleep(delay)
