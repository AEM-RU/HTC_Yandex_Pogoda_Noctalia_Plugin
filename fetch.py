#!/usr/bin/env python3
# Данные для плагина погоды Noctalia. Печатает JSON в stdout.
# Аргумент: URL городской страницы Яндекс.Погоды.

import gzip
import html
import json
import re
import sys
import urllib.request
import zlib
from datetime import datetime, timezone

USER_AGENT = (
    "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/131.0 Safari/537.36"
)
DEFAULT_URL = "https://yandex.ru/pogoda/ru/moscow"

WEEKDAYS = {
    "Понедельник": "Пн",
    "Вторник": "Вт",
    "Среда": "Ср",
    "Четверг": "Чт",
    "Пятница": "Пт",
    "Суббота": "Сб",
    "Воскресенье": "Вс",
}
MONTHS = {
    "января": "янв",
    "февраля": "фев",
    "марта": "мар",
    "апреля": "апр",
    "мая": "мая",
    "июня": "июн",
    "июля": "июл",
    "августа": "авг",
    "сентября": "сен",
    "октября": "окт",
    "ноября": "ноя",
    "декабря": "дек",
}


def fetch(url: str) -> str:
    req = urllib.request.Request(
        url,
        headers={
            "User-Agent": USER_AGENT,
            "Accept-Language": "ru-RU,ru;q=0.9",
            "Accept-Encoding": "gzip, deflate",
        },
    )
    with urllib.request.urlopen(req, timeout=25) as resp:
        raw = resp.read()
        encoding = resp.headers.get("Content-Encoding", "")
        if encoding == "gzip":
            raw = gzip.decompress(raw)
        elif encoding == "deflate":
            raw = zlib.decompress(raw)
    return raw.decode("utf-8", "replace")


def clean(fragment: str) -> str:
    s = re.sub(r"<br\s*/?>", " ", fragment)
    s = re.sub(r"<[^>]+>", " ", s)
    s = html.unescape(s)
    s = s.replace("\u200b", "").replace("\u200c", "").replace("\u200d", "")
    return re.sub(r"\s+", " ", s).strip()


def num(text: str) -> int:
    return int(text.replace("−", "-").replace("+", ""))


def parse_current(page: str) -> dict:
    text = ""
    for para in re.findall(r"<p[^>]*visuallyHidden[^>]*>(.*?)</p>", page, re.S):
        candidate = clean(para)
        if "погода сейчас:" in candidate:
            text = candidate
            break
    if not text:
        raise ValueError("не нашёл блок «погода сейчас»")

    def grab(pattern, default=""):
        m = re.search(pattern, text)
        return m.group(1) if m else default

    # Фраза целиком, вместе с «закончится около 13:00», но без дубля температуры.
    condition = grab(r"(?i)погода сейчас:\s*(.+?)(?:,\s*температура воздуха|\.|$)")
    temp = grab(r"Температура воздуха\s*([−+-]?\d+)°")
    feels = grab(r"ощущается как\s*([−+-]?\d+)°")
    if not temp:
        raise ValueError("не нашёл текущую температуру")
    return {
        "condition": condition,
        "condition_key": condition.lower(),
        "temp": num(temp),
        "feels": num(feels) if feels else None,
        "wind": grab(r"Скорость ветра\s*([\d,]+)\s*м/с"),
        "wind_dir": grab(r"Скорость ветра\s*[\d,]+\s*м/с,\s*([а-яё-]+)"),
        "humidity": grab(r"Влажность\s*(\d+)%"),
        "sunrise": grab(r"Восход\s*(\d{1,2}:\d{2})"),
        "sunset": grab(r"Закат\s*(\d{1,2}:\d{2})"),
    }


def parse_hourly(page: str) -> list[dict]:
    items, seen = [], set()
    blocks = re.findall(
        r'<li[^>]*class="AppHourlyItem_container[^"]*"[^>]*>(.*?)</li>', page, re.S
    )
    for block in blocks:
        iso = re.search(r'dateTime="([^"]+)"', block)
        time_label = re.search(r"<time[^>]*>(.*?)</time>", block, re.S)
        temp = re.search(
            r'<p[^>]*class="[^"]*AppHourlyItem_main[^"]*"[^>]*>(.*?)</p>', block, re.S
        )
        aria = re.search(
            r'<p[^>]*class="[^"]*A11Y_visuallyHidden[^"]*"[^>]*>(.*?)</p>', block, re.S
        )
        if not (iso and temp):
            continue
        temp_text = clean(temp.group(1))
        if not re.fullmatch(r"[−+-]?\d+°", temp_text):
            continue  # метки «Восход»/«Закат»
        if iso.group(1) in seen:
            continue
        seen.add(iso.group(1))
        aria_text = clean(aria.group(1)) if aria else ""
        condition = ""
        m = re.search(r",\s*([^,]+),\s*Ощущается", aria_text)
        if m:
            condition = m.group(1)
        items.append(
            {
                "iso": iso.group(1),
                "time": clean(time_label.group(1)) if time_label else "",
                "temp": num(temp_text.replace("°", "")),
                "condition": condition,
            }
        )
    if not items:
        raise ValueError("не нашёл почасовой прогноз")
    return items


DAILY_RE = re.compile(
    r"^(Сегодня|Завтра|Понедельник|Вторник|Среда|Четверг|Пятница|Суббота|Воскресенье),"
    r"\s*(\d{1,2})\s+([а-яё]+):\s*утром.*?"
    r"\bднём\s+([−+-]?\d+)°,\s*ощущается как\s*[−+-]?\d+°,\s*([^,]+),.*?"
    r"\bночью\s+([−+-]?\d+)°",
    re.S,
)


def parse_daily(page: str) -> list[dict]:
    days, seen = [], set()
    for para in re.findall(r"<p[^>]*visuallyHidden[^>]*>(.*?)</p>", page, re.S):
        text = clean(para)
        m = DAILY_RE.match(text)
        if not m:
            continue
        name, day, month, day_temp, condition, night_temp = m.groups()
        key = (name, day, month)
        if key in seen:
            continue
        seen.add(key)
        days.append(
            {
                "name": name,
                "day": int(day),
                "month": month,
                "temp_day": num(day_temp),
                "temp_night": num(night_temp),
                "condition": condition,
            }
        )
    if not days:
        raise ValueError("не нашёл прогноз на 7 дней")
    return days[:7]


def daily_url_for(city_url: str) -> str:
    base, sep, query = city_url.partition("?")
    url = base.rstrip("/") + "/details/7-day-weather"
    if sep:
        url += "?" + query
    return url


def main():
    city_url = sys.argv[1] if len(sys.argv) > 1 else DEFAULT_URL
    daily_url = daily_url_for(city_url)

    page = fetch(city_url)
    daily_page = fetch(daily_url)
    current = parse_current(page)
    hourly = parse_hourly(page)
    daily = parse_daily(daily_page)

    now = datetime.now(timezone.utc)
    future = []
    for item in hourly:
        try:
            ts = datetime.fromisoformat(item["iso"].replace("Z", "+00:00"))
        except ValueError:
            continue
        if ts > now:
            future.append(item)

    sunrise, sunset = current["sunrise"], current["sunset"]
    hours = []
    for item in future[:7]:
        time_text = item["time"].split(", ")[-1]
        is_day = True
        if sunrise and sunset and re.fullmatch(r"\d{1,2}:\d{2}", time_text):
            is_day = sunrise <= time_text <= sunset
        hours.append(
            {
                "time": time_text,
                "temp": item["temp"],
                "condition_key": item["condition"].lower(),
                "is_day": is_day,
            }
        )

    days = []
    for day in daily:
        name = day["name"] if day["name"] in ("Сегодня", "Завтра") else WEEKDAYS.get(
            day["name"], day["name"]
        )
        date = f"{day['day']} {MONTHS.get(day['month'], day['month'])}"
        days.append(
            {
                "name": name,
                "date": date,
                "temp_day": day["temp_day"],
                "temp_night": day["temp_night"],
                "condition_key": day["condition"].lower(),
            }
        )

    print(
        json.dumps(
            {
                "current": current,
                "hourly": hours,
                "daily": days,
                "updated": datetime.now().strftime("%H:%M"),
            },
            ensure_ascii=False,
        )
    )


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:  # noqa: BLE001
        print(f"weather-fetch: {exc}", file=sys.stderr)
        sys.exit(1)
