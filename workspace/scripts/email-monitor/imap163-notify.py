#!/usr/bin/env python3
"""
IMAP push-style monitor for 163 mail.
Polls every 30s for unseen mail, sends rich WeChat notifications.
Persists last-seen UIDs to survive service restarts.
Uses BODY.PEEK[i.MIME] for reliable attachment detection.
Downloads and forwards attachments via WeChat.
"""
import imaplib
import json
import logging
import os
import re
import time
import subprocess
import asyncio
import urllib.request
import urllib.parse
import email
import email.header
import email.utils
from datetime import datetime, timezone, timedelta
from pathlib import Path

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(message)s",
)
log = logging.getLogger("imap163-notify")

IMAP_PROXY = "127.0.0.1"
IMAP_PORT = 11433
POLL_S = 60
STAGGER_S = 10  # stagger between accounts (seconds)
TZ = timezone(timedelta(hours=8))
OPENCLAW_BIN = "/home/para26/.npm-global/bin/openclaw"
FEISHU_TARGET = "ou_e347c0a3fcb044938d2276d747982621"
# Feishu kun app credentials (from .env)
FEISHU_APP_ID = os.environ.get("FEISHU_KUN_APP_ID", "")
FEISHU_APP_SECRET = os.environ.get("FEISHU_KUN_APP_SECRET", "")
TOKEN_FILE = Path("/tmp/imap163-feishu-token.json")

def _feishu_token():
    """Get cached tenant_access_token or refresh."""
    import time as _t
    now = _t.time()
    if TOKEN_FILE.exists():
        try:
            cached = json.loads(TOKEN_FILE.read_text())
            if cached.get("expires_at", 0) > now + 60:
                return cached["token"]
        except Exception:
            pass
    data = json.dumps({"app_id": FEISHU_APP_ID, "app_secret": FEISHU_APP_SECRET}).encode()
    req = urllib.request.Request(
        "https://open.feishu.cn/open-apis/auth/v3/tenant_access_token/internal",
        data=data, headers={"Content-Type": "application/json"}, method="POST",
    )
    with urllib.request.urlopen(req, timeout=10) as resp:
        result = json.loads(resp.read())
    token = result.get("tenant_access_token", "")
    expires_in = result.get("expires_in", 7200)
    TOKEN_FILE.write_text(json.dumps({"token": token, "expires_at": now + expires_in}))
    return token

def feishu_send_text(text, target=None):
    """Send a text message via Feishu API."""
    target = target or FEISHU_TARGET
    token = _feishu_token()
    body = json.dumps({
        "receive_id": target, "msg_type": "text",
        "content": json.dumps({"text": text}, ensure_ascii=False),
    }).encode("utf-8")
    req = urllib.request.Request(
        "https://open.feishu.cn/open-apis/im/v1/messages?receive_id_type=open_id",
        data=body, headers={"Content-Type": "application/json", "Authorization": f"Bearer {token}"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=15) as resp:
        result = json.loads(resp.read())
    if result.get("code") != 0:
        raise Exception(f"Feishu API error: {result.get('msg','')}")
    return result

def feishu_send_file(file_path, file_name, target=None):
    """Upload a file and send as file message via Feishu."""
    target = target or FEISHU_TARGET
    token = _feishu_token()
    boundary = "----" + str(int(_t.time() * 1e6))
    with open(file_path, "rb") as f:
        content = f.read()
    lines = []
    for field, val in [("file_type", "stream"), ("file_name", file_name)]:
        lines.append(f"--{boundary}".encode())
        lines.append(f'Content-Disposition: form-data; name="{field}"'.encode())
        lines.append(b"")
        lines.append(val.encode())
    lines.append(f"--{boundary}".encode())
    lines.append(f'Content-Disposition: form-data; name="file"; filename="{file_name}"'.encode())
    lines.append(b"Content-Type: application/octet-stream")
    lines.append(b"")
    lines.append(content)
    lines.append(f"--{boundary}--".encode())
    upload_body = b"\r\n".join(lines)
    upload_req = urllib.request.Request(
        "https://open.feishu.cn/open-apis/im/v1/files",
        data=upload_body,
        headers={"Content-Type": f"multipart/form-data; boundary={boundary}", "Authorization": f"Bearer {token}"},
        method="POST",
    )
    with urllib.request.urlopen(upload_req, timeout=60) as resp:
        upload_result = json.loads(resp.read())
    if upload_result.get("code") != 0:
        raise Exception(f"Feishu upload error: {upload_result.get('msg','')}")
    file_key = upload_result["data"]["file_key"]
    msg_body = json.dumps({
        "receive_id": target, "msg_type": "file",
        "content": json.dumps({"file_key": file_key}, ensure_ascii=False),
    }).encode("utf-8")
    send_req = urllib.request.Request(
        "https://open.feishu.cn/open-apis/im/v1/messages?receive_id_type=open_id",
        data=msg_body,
        headers={"Content-Type": "application/json", "Authorization": f"Bearer {token}"},
        method="POST",
    )
    with urllib.request.urlopen(send_req, timeout=30) as resp:
        send_result = json.loads(resp.read())
    if send_result.get("code") != 0:
        raise Exception("Feishu send error: " + str(send_result))
    return send_result


SEEN_DIR = Path("/tmp/imap163-uids")
ATTACH_DIR = Path("/tmp/imap163-attachments")
MAX_BODY_CHARS = 3000

ACCOUNTS = {
    "dev163":  ("shijiaqi_develop@163.com", os.environ.get("IMAP_DEV163_PASS", ""), "shijiaqi_develop@163.com"),
    "self163": ("shijiaqi_self@163.com",    os.environ.get("IMAP_SELF163_PASS", ""), "shijiaqi_self@163.com"),
    "inv163":  ("shijiaqi_inv@163.com",     os.environ.get("IMAP_INV163_PASS", ""), "shijiaqi_inv@163.com"),
}

ACCOUNT_LABELS = {
    "dev163":  "shijiaqi_develop@163.com",
    "self163": "shijiaqi_self@163.com",
    "inv163":  "shijiaqi_inv@163.com",
}

# ---------- MIME helpers ----------

def decode_mime(s):
    if not s:
        return ""
    parts = []
    for chunk, enc in email.header.decode_header(s):
        if isinstance(chunk, bytes):
            parts.append(chunk.decode(enc or "utf-8", errors="replace"))
        else:
            parts.append(chunk)
    return " ".join(parts)

def parse_from(raw):
    name, addr = email.utils.parseaddr(raw)
    name = decode_mime(name) if name else addr.split("@")[0]
    return name, addr

def unfold_header(raw):
    return re.sub(r"\r?\n\s+", "", raw)

def extract_body_preview(msg):
    body = ""
    for part in msg.walk():
        ct = part.get_content_type()
        if ct == "text/plain" and not body:
            try:
                payload = part.get_payload(decode=True)
                if payload:
                    charset = part.get_content_charset() or "utf-8"
                    raw = payload.decode(charset, errors="replace")
                    lines = [l.strip() for l in raw.split("\n") if l.strip()]
                    body = "\n".join(lines)
            except Exception:
                pass
        elif not body and ct == "text/html":
            try:
                payload = part.get_payload(decode=True)
                if payload:
                    charset = part.get_content_charset() or "utf-8"
                    raw = payload.decode(charset, errors="replace")
                    raw = re.sub(r"<[^>]+>", "\n", raw)
                    raw = re.sub(r"\n{3,}", "\n\n", raw)
                    lines = [l.strip() for l in raw.split("\n") if l.strip()]
                    body = "\n".join(lines)
            except Exception:
                pass
    if not body:
        return ""
    if len(body) > MAX_BODY_CHARS:
        body = body[:MAX_BODY_CHARS] + "\n\n... (正文过长，已截断)"
    return body

# ---------- Attachment detection via MIME parts ----------

def _check_part(conn, uid, part_path, attachments):
    """Check a single MIME part (e.g., '2', '1.2') for attachments.
    Returns True if the part is multipart (should recurse)."""
    try:
        _, md = conn.uid("fetch", uid, f"(BODY.PEEK[{part_path}.MIME])")
        if not md or not md[0]:
            return False
        r = md[0][1]
        if isinstance(r, bytes):
            r = r.decode("utf-8", errors="replace")
        if not r.strip():
            return False

        u = unfold_header(r)
        ct_line = cd_line = ""
        for line in u.split("\r\n"):
            ll = line.lower().strip()
            if ll.startswith("content-type:"):
                ct_line = line
            elif ll.startswith("content-disposition:"):
                cd_line = line

        is_multipart = "multipart/" in ct_line.lower()

        if not is_multipart:
            combined = ct_line + " " + cd_line
            fn = ""
            for pat in [r'''name\s*=\s*"([^"]*)"''',
                         r'''filename\s*=\s*"([^"]*)"''',
                         r'''filename\s*=\s*([^;\s]+)''']:
                m = re.search(pat, combined, re.IGNORECASE)
                if m:
                    fn = decode_mime(m.group(1).strip().strip('"'))
                    break
            if fn and not any(fn == f for _, f in attachments):
                attachments.append((part_path, fn))
        return is_multipart
    except (IndexError, TypeError, StopIteration):
        return False
    except Exception as e:
        log.debug(f"Part {part_path}: {e}")
        return False


def scan_mime_parts(conn, uid):
    """Scan all MIME parts recursively and return [(part_path, filename), ...]."""
    attachments = []
    try:
        _, ct_data = conn.uid("fetch", uid, "(BODY.PEEK[HEADER.FIELDS (CONTENT-TYPE)])")
        r = ct_data[0][1]
        if isinstance(r, bytes):
            r = r.decode("utf-8", errors="replace")
        if "multipart/" not in unfold_header(r).lower():
            return attachments
    except Exception:
        pass

    # Scan top-level parts (1, 2, 3, ...)
    for i in range(1, 21):
        is_multipart = _check_part(conn, uid, str(i), attachments)
        # If part i is multipart, scan its sub-parts (i.1, i.2, i.3, ...)
        if is_multipart:
            for j in range(1, 11):
                sub_path = f"{i}.{j}"
                _check_part(conn, uid, sub_path, attachments)

    return attachments

def download_attachment(conn, uid, part_num, filename, save_path):
    """Download a MIME part from IMAP, properly decode base64, save to disk.
    
    IMAP BODY.PEEK[part_num] returns only the body WITHOUT MIME headers.
    We separately fetch BODY.PEEK[part_num.MIME] to check Content-Transfer-Encoding.
    """
    log.info(f"Downloading part {part_num}: {filename}")

    # 1. Check MIME headers for Content-Transfer-Encoding
    is_base64 = False
    try:
        _, mime_data = conn.uid("fetch", uid, f"(BODY.PEEK[{part_num}.MIME])")
        mime_raw = mime_data[0][1]
        if isinstance(mime_raw, bytes):
            mime_raw = mime_raw.decode("utf-8", errors="replace")
        is_base64 = "base64" in mime_raw.lower()
    except Exception:
        pass

    # 2. Fetch the raw body
    _, data = conn.uid("fetch", uid, f"(BODY.PEEK[{part_num}])")
    raw = data[0][1]

    # 3. Decode
    if is_base64:
        # Manual base64 decode: BODY.PEEK[part] returns body-only without headers
        text = raw.decode("latin-1") if isinstance(raw, bytes) else raw
        b64_text = "".join(line.strip() for line in text.split("\r\n") if line.strip())
        import base64 as b64mod
        payload = b64mod.b64decode(b64_text)
    else:
        # Might be binary already (e.g., 8bit encoding)
        payload = raw if isinstance(raw, bytes) else raw.encode("latin-1")

    if payload:
        size_mb = len(payload) / (1024 * 1024)
        log.info(f"Saved {filename} ({size_mb:.1f} MB)")
        with open(save_path, "wb") as f:
            f.write(payload)
    else:
        raise Exception(f"Cannot decode payload for part {part_num}")

# ---------- WeChat notification ----------

def notify(account_key, subject, from_name, from_addr, body_preview, attachments, date_str):
    label = ACCOUNT_LABELS.get(account_key, account_key)
    from_line = from_name if from_name else ""
    if from_addr:
        from_line += f" <{from_addr}>" if from_line else from_addr

    lines = [f"\U0001f4e9 **{label}** 新邮件"]
    lines.append(f"\u53d1\u4ef6\u4eba\uff1a{from_line}")
    lines.append(f"\u4e3b\u9898\uff1a{subject[:150]}")
    if date_str:
        lines.append(f"\u65f6\u95f4\uff1a{date_str}")
    if body_preview:
        lines.append("")
        lines.append(body_preview)
    if attachments:
        lines.append("")
        names = "\u3001".join(a[:60] for a in attachments)
        lines.append(f"\U0001f4ce \u9644\u4ef6({len(attachments)}\u4e2a)\uff1a{names}")

    msg_text = "\n".join(lines)
    try:
        feishu_send_text(msg_text)
        log.info(f"Notified: [{account_key}] {subject[:60]}")
    except Exception as e:
        log.error(f"Notify error [{account_key}]: {e}")

# ---------- IMAP ----------

def get_seen_file(name):
    SEEN_DIR.mkdir(parents=True, exist_ok=True)
    return SEEN_DIR / f"{name}.txt"

def load_seen_uids(name):
    f = get_seen_file(name)
    if f.exists() and f.read_text().strip():
        return set(f.read_text().strip().split(","))
    return set()

def save_seen_uids(name, uids):
    strs = sorted(u.decode() if isinstance(u, bytes) else u for u in uids)
    get_seen_file(name).write_text(",".join(strs))

def get_all_uids(name, login, password):
    """Get ALL mailbox UIDs (baseline on first run)."""
    try:
        conn = imaplib.IMAP4(IMAP_PROXY, IMAP_PORT)
        conn.login(login, password)
        conn.select("INBOX")
        _, data = conn.uid("search", None, "ALL")
        conn.logout()
        if not data[0]:
            return set()
        return set(u.decode() if isinstance(u, bytes) else u for u in data[0].split())
    except Exception as e:
        log.warning(f"[{name}] Search error: {e}")
        return None


def get_newer_uids(name, login, password, seen_uids):
    """Incremental check: only fetch UIDs larger than the max seen.
    Catches new emails even if already marked SEEN by other clients."""
    try:
        if not seen_uids:
            return get_all_uids(name, login, password)
        max_seen = max(int(u) for u in seen_uids)
        conn = imaplib.IMAP4(IMAP_PROXY, IMAP_PORT)
        conn.login(login, password)
        conn.select("INBOX")
        _, data = conn.uid("search", None, f"UID {max_seen + 1}:*")
        conn.logout()
        if not data[0]:
            return set()
        return set(u.decode() if isinstance(u, bytes) else u for u in data[0].split())
    except Exception as e:
        log.warning(f"[{name}] Search error: {e}")
        return None

def fetch_and_notify(name, login, password, account_email, uids):
    try:
        conn = imaplib.IMAP4(IMAP_PROXY, IMAP_PORT)
        conn.login(login, password)
        conn.select("INBOX")

        for uid in sorted(uids):
            # 1. Scan MIME parts for attachments
            att_results = scan_mime_parts(conn, uid)
            attachment_list = [fn for _, fn in att_results]
            log.info(f"[{name}] UID {uid}: {len(attachment_list)} attachments: {attachment_list}")

            # 2. Fetch headers
            _, hdr = conn.uid("fetch", uid, "(BODY.PEEK[HEADER.FIELDS (FROM SUBJECT DATE)])")
            hdr_raw = hdr[0][1].decode("utf-8", errors="replace")
            subject = from_raw = date_raw = ""
            for line in hdr_raw.split("\r\n"):
                l = line.lower().strip()
                if l.startswith("subject:"):
                    subject = line[8:].strip()
                elif l.startswith("from:"):
                    from_raw = line[5:].strip()
                elif l.startswith("date:"):
                    date_raw = line[5:].strip()

            # 3. Fetch body (first 50KB)
            body_text = ""
            try:
                _, bdata = conn.uid("fetch", uid, "(BODY.PEEK[]<0.51200>)")
                if bdata and bdata[0]:
                    raw_msg = bdata[0][1]
                    if isinstance(raw_msg, bytes) and len(raw_msg) > 20:
                        parsed = email.message_from_bytes(raw_msg)
                        body_text = extract_body_preview(parsed)
            except Exception as e:
                log.debug(f"[{name}] Body: {e}")

            subject = decode_mime(subject)
            from_name, from_addr = parse_from(from_raw)
            date_str = ""
            if date_raw:
                try:
                    dt = email.utils.parsedate_to_datetime(date_raw)
                    date_str = dt.astimezone(TZ).strftime("%m-%d %H:%M")
                except Exception:
                    date_str = date_raw[:20]

            # 4. Send text notification
            notify(name, subject, from_name, from_addr, body_text, attachment_list, date_str)

            # 5. Send attachment files
            if att_results:
                ATTACH_DIR.mkdir(parents=True, exist_ok=True)
                for part_num, fn in att_results:
                    try:
                        safe_name = re.sub(r'[^\w.-]', '_', fn)
                        save_path = str(ATTACH_DIR / safe_name)
                        download_attachment(conn, uid, part_num, fn, save_path)
                        log.info(f"[{name}] Sending attachment: {fn} ({save_path})")
                        try:
                            feishu_send_file(save_path, fn)
                            log.info(f"[{name}] Attachment sent OK: {fn}")
                        except Exception as att_e:
                            log.warning(f"[{name}] Attachment send failed ({fn}): {att_e}")
                    except Exception as att_e:
                        log.error(f"[{name}] Attachment send failed ({fn}): {att_e}")

        conn.logout()
    except Exception as e:
        log.error(f"[{name}] Fetch error: {e}")

# ---------- Watcher ----------

async def watch_account(name, login, password, stagger_secs=0):
    # Stagger initial connection to avoid simultaneous reconnects
    if stagger_secs:
        await asyncio.sleep(stagger_secs)

    seen_uids = load_seen_uids(name)
    if not seen_uids:
        current = get_all_uids(name, login, password)
        if current is not None:
            seen_uids = current
            save_seen_uids(name, seen_uids)
    log.info(f"[{name}] Tracking {len(seen_uids)} UIDs")
    errors = 0

    while True:
        await asyncio.sleep(POLL_S)
        current = get_newer_uids(name, login, password, seen_uids)
        if current is None:
            errors += 1
            if errors > 5:
                log.error(f"[{name}] Too many errors, restarting")
                errors = 0
            continue
        errors = 0
        new_uids = current - seen_uids
        if new_uids:
            log.info(f"[{name}] {len(new_uids)} new mail(s): {sorted(new_uids)}")
            try:
                _, _, ae = ACCOUNTS[name]
                fetch_and_notify(name, login, password, ae, new_uids)
            except Exception as e:
                log.error(f"[{name}] Notify failed: {e}")
        seen_uids |= new_uids
        save_seen_uids(name, seen_uids)
async def main():

    pidfile = Path("/tmp/imap163-notify.pid")
    if pidfile.exists():
        try:
            old_pid = int(pidfile.read_text().strip())
            os.kill(old_pid, 0)
            log.info(f"Already running (PID {old_pid}), exiting.")
            return
        except (ProcessLookupError, ValueError, OSError):
            pass
    pidfile.write_text(str(os.getpid()))
    tasks = [watch_account(name, l, p, stagger_secs=i * STAGGER_S) for i, (name, (l, p, _)) in enumerate(ACCOUNTS.items())]
    log.info(f"IMAP notify watcher started (PID {os.getpid()}) - {len(tasks)} accounts")
    await asyncio.gather(*tasks)

if __name__ == "__main__":
    asyncio.run(main())
