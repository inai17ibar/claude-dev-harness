"""usage_parse.py — Claude のプラン使用量 (5時間枠・週の枠) を1行にまとめる。

使い方: python3 -I usage_parse.py < 入力
入力は次のどちらでもよい。
  - claude -p --output-format stream-json --verbose の出力 (1行1 JSON)。
    rate_limit_event の行から読む
  - ステータスラインが書き出したスナップショット
    ({"rate_limits": {"five_hour": {"used_percentage", "resets_at"}, "seven_day": {...}}})
出力: "<5h使用率%> <5hリセットepoch> <週使用率%> <週リセットepoch>"。
分からない値は "-"。どちらの枠も読めなければ何も出さず終了コード 1。

rate_limit_event の正確な形は公開されていない。0〜1 の割合とリセット時刻が載ることは
確かめてあるが、キー名は決め打ちせず、枠の名前らしいキーとその下の数値を探す。
"""
import json
import re
import sys
from datetime import datetime

FIVE = re.compile(r"(five|5_?h|session)", re.I)
WEEK = re.compile(r"(seven|7_?d|week)", re.I)
PCT_KEYS = ("used_percentage", "percent_used", "used_percent")
FRAC_KEYS = ("utilization", "used_fraction", "usage", "used")
RESET_KEYS = ("resets_at", "reset_at", "resetsAt", "resetAt", "reset")


def to_epoch(v):
    if isinstance(v, bool):
        return None
    if isinstance(v, (int, float)):
        return int(v / 1000) if v > 1e12 else int(v)
    if isinstance(v, str):
        try:
            return int(datetime.fromisoformat(v.replace("Z", "+00:00")).timestamp())
        except ValueError:
            return int(float(v)) if re.fullmatch(r"\d+(\.\d+)?", v) else None
    return None


def window(obj):
    """{使用率, リセット} を持つ dict なら (pct, reset) を返す。"""
    if not isinstance(obj, dict):
        return None
    pct = None
    for k in PCT_KEYS:
        if isinstance(obj.get(k), (int, float)) and not isinstance(obj.get(k), bool):
            pct = float(obj[k])
            break
    if pct is None:
        for k in FRAC_KEYS:
            v = obj.get(k)
            if isinstance(v, (int, float)) and not isinstance(v, bool):
                # 0〜1 の割合。1 を超えるものは既に % とみなす
                pct = float(v) * 100 if v <= 1 else float(v)
                break
    if pct is None:
        return None
    reset = None
    for k in RESET_KEYS:
        if k in obj:
            reset = to_epoch(obj[k])
            if reset is not None:
                break
    return (max(0.0, min(pct, 100.0)), reset)


def kind_of(name, obj):
    """キー名か、中の type / window / rate_limit_type から枠の種類を決める。"""
    labels = [name or ""]
    if isinstance(obj, dict):
        for k in ("type", "window", "rate_limit_type", "rateLimitType", "name"):
            if isinstance(obj.get(k), str):
                labels.append(obj[k])
    text = " ".join(labels)
    if FIVE.search(text):
        return "five"
    if WEEK.search(text):
        return "week"
    return None


def collect(node, found, name=None):
    if isinstance(node, dict):
        w = window(node)
        k = kind_of(name, node)
        if w and k and k not in found:
            found[k] = w
        for key, val in node.items():
            collect(val, found, key)
    elif isinstance(node, list):
        for val in node:
            collect(val, found, name)


def main():
    found = {}
    raw = sys.stdin.read()
    docs = []
    try:
        docs.append(json.loads(raw))
    except ValueError:
        for line in raw.splitlines():
            line = line.strip()
            if not line.startswith("{"):
                continue
            try:
                docs.append(json.loads(line))
            except ValueError:
                continue
    for doc in docs:
        if not isinstance(doc, dict):
            continue
        if "rate_limit" in str(doc.get("type", "")) or "rate_limits" in doc:
            one = {}
            collect(doc, one)
            # 同じ枠が何度も出たら後の行 (新しい値) を使う
            found.update(one)
    if not found:
        return 1

    def fmt(k):
        if k not in found:
            return "- -"
        pct, reset = found[k]
        return "%d %s" % (round(pct), reset if reset is not None else "-")

    print(fmt("five"), fmt("week"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
