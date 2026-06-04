import requests
import time
from concurrent.futures import ThreadPoolExecutor

URLS = [
    "https://example.com",
    "https://www.wikipedia.org",
    "https://www.gnu.org",
    "https://www.kernel.org",
    "https://github.com",
]

def fetch(url):
    while True:
        try:
            requests.get(url, timeout=5)
        except:
            pass
        time.sleep(0.2)

with ThreadPoolExecutor(max_workers=10) as executor:
    for url in URLS * 2:
        executor.submit(fetch, url)

    while True:
        time.sleep(1)
