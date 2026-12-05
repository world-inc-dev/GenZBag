#!/usr/bin/env python3
import argparse
import json
import sys
import time
import urllib.error
import urllib.request


def fetch(url, headers=None, timeout=20):
    request = urllib.request.Request(url, headers=headers or {})
    with urllib.request.urlopen(request, timeout=timeout) as response:
        body = response.read()
        return response.status, dict(response.headers.items()), body


def check(name, url, headers=None, marker=None, allowed_statuses=(200,), retries=3, delay=10):
    last_error = None
    for attempt in range(1, retries + 1):
        try:
            status, _, body = fetch(url, headers)
            if status not in allowed_statuses:
                raise RuntimeError(f"HTTP {status}")
            if marker:
                text = body.decode("utf-8", errors="replace")
                if marker not in text:
                    raise RuntimeError(f"Expected marker not found: {marker}")
            return {"name": name, "url": url, "status": "ok", "http_status": status}
        except urllib.error.HTTPError as error:
            if error.code in allowed_statuses:
                return {"name": name, "url": url, "status": "ok", "http_status": error.code}
            last_error = str(error)
            if attempt < retries:
                time.sleep(delay)
        except (urllib.error.URLError, TimeoutError, RuntimeError) as error:
            last_error = str(error)
            if attempt < retries:
                time.sleep(delay)
    return {"name": name, "url": url, "status": "failed", "error": last_error}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--frontend", default="https://world-inc-dev.github.io/GenZBag/")
    parser.add_argument("--supabase", default="https://pihesnxftmrzmsoikvfz.supabase.co")
    parser.add_argument("--publishable-key", default="sb_publishable_r14npkqDg7b8nthhvljX3A_HugjXL1S")
    args = parser.parse_args()

    headers = {"apikey": args.publishable_key, "Accept": "application/json"}
    checks = [
        check("member frontend", args.frontend + "index.html", marker="<html", retries=5),
        check("administrator frontend", args.frontend + "admin.html", marker="ADMINISTRATION CONSOLE", retries=5),
        check("web manifest", args.frontend + "manifest.webmanifest", marker='"start_url"', retries=5),
        check("service worker", args.frontend + "sw.js", marker="genzbag-shell-", retries=5),
        check("Supabase REST", args.supabase + "/rest/v1/", headers=headers, allowed_statuses=(200, 401), retries=5),
        check("Supabase Auth", args.supabase + "/auth/v1/health", headers=headers, retries=5),
    ]
    report = {
        "status": "ok" if all(item["status"] == "ok" for item in checks) else "failed",
        "checked_at": int(time.time()),
        "checks": checks,
    }
    print(json.dumps(report, indent=2))
    return 0 if report["status"] == "ok" else 1


if __name__ == "__main__":
    sys.exit(main())
