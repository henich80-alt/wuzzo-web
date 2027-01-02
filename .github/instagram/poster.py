"""Stellt geplante Wuzzo-Beitraege auf Instagram. Der Schluessel kommt nur aus dem GitHub-Secret INSTAGRAM_TOKEN.
Aufruf: poster.py [pruefen]   pruefen = nur testen, nichts veroeffentlichen."""
import json, os, sys, time, urllib.error, urllib.parse, urllib.request
from datetime import date, datetime, timedelta
from pathlib import Path
from zoneinfo import ZoneInfo

API = "https://graph.facebook.com/v26.0"
BILDER = "https://wuzzo.de/werbung/instagram/"
KONTO = "wuzzo.1980"
NACHHOLEN = 2  # Tage
AKTION = "https://hbusxiioorpsskzvjxza.supabase.co/rest/v1/rpc/aktion_info"
AKTION_KEY = "sb_publishable_ZUZ5BuGvwXJWtzaN9OrASQ_mzcCslb1"  # oeffentlicher Schluessel wie auf wuzzo.de/hallo


def ruf(pfad, token, daten=None, **frage):
    url = f"{API}/{pfad}" + ("?" + urllib.parse.urlencode(frage) if frage else "")
    body = urllib.parse.urlencode(daten).encode() if daten is not None else None
    anfrage = urllib.request.Request(url, data=body, headers={"Authorization": "Bearer " + token})
    try:
        with urllib.request.urlopen(anfrage, timeout=60) as r:
            return json.load(r)
    except urllib.error.HTTPError as e:
        try:
            f = json.load(e).get("error", {})
        except ValueError:
            f = {}
        # Meldung nie ungefiltert ausgeben: das Protokoll ist oeffentlich
        text = str(f.get("message", "")).replace(token, "***")
        sys.exit(f"Fehler von Instagram ({e.code}, Code {f.get('code')}): {text}")


def aktion_laeuft():
    try:
        r = urllib.request.Request(AKTION, data=b"{}", headers={"apikey": AKTION_KEY, "Content-Type": "application/json"})
        with urllib.request.urlopen(r, timeout=30) as a:
            d = json.load(a)
        return bool(d and d.get("aktiv") and d.get("frei", 0) > 0)
    except Exception:
        return False


def faellig(liste, heute, schon, aktion=aktion_laeuft):
    for b in sorted(liste, key=lambda x: x["datum"]):
        tag = date.fromisoformat(b["datum"])
        if not heute - timedelta(days=NACHHOLEN) <= tag <= heute:
            continue
        if b["text"].strip() in schon:
            continue
        if b.get("nur_wenn_aktion") and not aktion():
            print("Aktion ist vorbei oder nicht pruefbar, Beitrag wird uebersprungen:", b["datum"])
            continue
        return b
    return None


def main():
    pruefen = "pruefen" in sys.argv[1:]
    token = os.environ.get("INSTAGRAM_TOKEN", "").strip()
    if not token:
        print("Noch kein Schluessel INSTAGRAM_TOKEN hinterlegt. Es wurde nichts veroeffentlicht.")
        sys.exit(1 if pruefen else 0)
    liste = json.loads((Path(__file__).parent / "beitraege.json").read_text(encoding="utf-8"))
    konten = ruf("me/assigned_instagram_accounts", token, fields="id,username").get("data", [])
    ig = next((k["id"] for k in konten if k.get("username") == KONTO), None)
    if not ig:
        sys.exit(f"Der Schluessel gehoert nicht zu {KONTO}. Es wurde nichts veroeffentlicht.")
    medien = ruf(f"{ig}/media", token, fields="caption", limit=50).get("data", [])
    schon = {(m.get("caption") or "").strip() for m in medien}
    heute = datetime.now(ZoneInfo("Europe/Berlin")).date()
    b = faellig(liste, heute, schon)
    print("Verbindung zu", KONTO, "steht. Faellig:", b["datum"] if b else "nichts")
    if pruefen or not b:
        return
    c = ruf(f"{ig}/media", token, {"image_url": BILDER + b["bild"], "caption": b["text"], "alt_text": b["alt"]})["id"]
    for _ in range(20):
        s = ruf(c, token, fields="status_code").get("status_code")
        if s == "FINISHED":
            break
        if s in ("ERROR", "EXPIRED"):
            sys.exit("Instagram konnte das Bild nicht verarbeiten.")
        time.sleep(10)
    else:
        sys.exit("Instagram braucht zu lange. Naechster Versuch morgen.")
    ruf(f"{ig}/media_publish", token, {"creation_id": c})
    print("Veroeffentlicht:", b["datum"])


if __name__ == "__main__":
    main()
