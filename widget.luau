--!nonstrict
-- HTC-style desktop flip clock: system time and date, weather from Yandex Pogoda.

local BAR_W = 400
local BAR_PAD = 14
local BAR_PAD_V = 8
local BAR_GAP = 8
local CARD_GAP = 12
local CARD_W = (BAR_W - CARD_GAP) / 2
local CARD_H = CARD_W
local ICON_SIZE = 58
local TEMP_W = 96
local TOP_INSET = 6 -- room for the top page leaf, which overflows the square card
local ANIM_MS = 260
local ICON_DIR = (noctalia.pluginDir() or ".") .. "/icons/"
local CARD_IMAGE = ICON_DIR .. "card.png"

local timeFormat = tostring(noctalia.getConfig("time_format") or "24")
local refreshMinutes = tonumber(noctalia.getConfig("refresh_minutes")) or 15
if refreshMinutes < 5 then
  refreshMinutes = 5
end
local refreshMs = refreshMinutes * 60 * 1000

local data = nil
local errorText = nil
local fetching = false
local lastFetchMs = 0

local DAY_KEYS = {
  "days.sun", "days.mon", "days.tue", "days.wed",
  "days.thu", "days.fri", "days.sat",
}
local MONTH_KEYS = {
  "months.jan", "months.feb", "months.mar", "months.apr",
  "months.may", "months.jun", "months.jul", "months.aug",
  "months.sep", "months.oct", "months.nov", "months.dec",
}

local shown = os.date("%H:%M")
local target = shown
local animStart = nil
local animHours = false
local scale = 1

local function tr(key)
  local text = noctalia.tr(key)
  if text == nil or text == "" then
    return key
  end
  return text
end

local function tempText(value)
  if value == nil then
    return "—"
  end
  return (string.gsub(tostring(value), "-", "−")) .. "°"
end

local function timeParts()
  local now = os.date("*t")
  local hour = now.hour
  local suffix = nil
  if timeFormat == "12" then
    suffix = hour >= 12 and "PM" or "AM"
    hour = hour % 12
    if hour == 0 then
      hour = 12
    end
  end
  return string.format("%02d", hour), string.format("%02d", now.min), suffix
end

local function dateText()
  local now = os.date("*t")
  return tr(DAY_KEYS[now.wday]) .. ", " .. now.day .. " " .. tr(MONTH_KEYS[now.month])
end

local function isDaytime(current)
  local sunrise, sunset = current.sunrise, current.sunset
  if sunrise and sunset and #sunrise > 0 and #sunset > 0 then
    local now = os.date("%H:%M")
    return now >= sunrise and now <= sunset
  end
  local hour = tonumber(os.date("%H")) or 12
  return hour >= 7 and hour < 20
end

local function iconFor(condition, day)
  local c = string.lower(condition or "")
  if string.find(c, "гроза", 1, true) then
    return "thunder"
  end
  if string.find(c, "снег", 1, true) or string.find(c, "метель", 1, true) then
    return "snow"
  end
  if
    string.find(c, "дождь", 1, true)
    or string.find(c, "ливень", 1, true)
    or string.find(c, "морось", 1, true)
  then
    return "rain"
  end
  if
    string.find(c, "туман", 1, true)
    or string.find(c, "дымка", 1, true)
    or string.find(c, "мгла", 1, true)
  then
    return "fog"
  end
  if string.find(c, "ясно", 1, true) then
    return day and "sun" or "moon"
  end
  if string.find(c, "проясн", 1, true) or string.find(c, "малооблачно", 1, true) then
    return day and "cloud-sun" or "cloud-moon"
  end
  return "cloud"
end

local function digit(text)
  return ui.label({
    text = text,
    fontSize = 166,
    fontWeight = "thin",
    fontFamily = "Adwaita Sans",
    baseline = "inkCentered",
    color = "#1C1C1C",
  })
end

local function cardLayer(index, offset, opacity)
  return ui.image({
    path = CARD_IMAGE,
    width = CARD_W,
    height = CARD_H,
    opacity = opacity,
    translateY = offset - index * CARD_H,
  })
end

local function flipCard(text, suffix, cardScale)
  local content
  if suffix then
    content = ui.column({
      width = CARD_W,
      height = CARD_H,
      translateY = -CARD_H,
    }, {
      ui.column({ width = CARD_W, height = CARD_H, align = "center", justify = "center" }, {
        digit(text),
      }),
      ui.row({
        width = CARD_W,
        height = CARD_H,
        justify = "end",
        align = "end",
        paddingH = 11,
        paddingV = 7,
        translateY = -CARD_H,
      }, {
        ui.label({ text = suffix, fontSize = 13, fontWeight = "bold", color = "#5A5A5A" }),
      }),
    })
  else
    content = ui.column({
      width = CARD_W,
      height = CARD_H,
      translateY = -CARD_H,
      align = "center",
      justify = "center",
    }, {
      digit(text),
    })
  end
  return ui.column({ width = CARD_W, height = CARD_H }, {
    -- One leaf peeks below and one above; both reuse the card texture.
    cardLayer(0, 4, 1),
    cardLayer(1, -4, 1),
    ui.column({ width = CARD_W, height = CARD_H, translateY = -2 * CARD_H, scaleY = cardScale }, {
      cardLayer(0, 0, 1),
      content,
    }),
  })
end

local function weatherBar()
  if data == nil or data.current == nil then
    return ui.row({
      width = BAR_W,
      fill = "surface_container/0.65",
      border = "on_surface/0.08",
      borderWidth = 1,
      radius = 14,
      paddingH = BAR_PAD,
      paddingV = 12,
      gap = 10,
      align = "center",
    }, {
      ui.glyph({ name = "cloud", size = 28, color = "on_surface_variant" }),
      ui.label({ text = errorText or "Загрузка…", fontSize = 14, color = "on_surface" }),
    })
  end

  local current = data.current
  local today = (data.daily or {})[1] or {}
  local day = isDaytime(current)
  local barH = BAR_PAD_V * 2 + ICON_SIZE

  -- Stack the bar background, icon and content so the icon center sits on the bar top edge.
  return ui.column({ width = BAR_W, height = barH, align = "center" }, {
    ui.row({
      width = BAR_W,
      height = barH,
      fill = "surface_container/0.65",
      border = "on_surface/0.08",
      borderWidth = 1,
      radius = 14,
    }),
    ui.image({
      path = ICON_DIR .. iconFor(current.condition, day) .. ".png",
      width = ICON_SIZE,
      height = ICON_SIZE,
      scale = 1.8,
      translateY = -(barH + ICON_SIZE / 2),
    }),
    ui.row({
      width = BAR_W,
      height = barH,
      paddingH = BAR_PAD,
      paddingV = BAR_PAD_V,
      gap = BAR_GAP,
      align = "center",
      translateY = -(barH + ICON_SIZE),
    }, {
      ui.column({ gap = 1, flexGrow = 1, minHeight = ICON_SIZE, justify = "center" }, {
        ui.label({
          text = dateText(),
          fontSize = 13,
          color = "on_surface_variant",
          maxLines = 1,
        }),
        -- 11px and 3 lines fit the full condition + «закончится около…».
        ui.label({
          text = current.condition or "—",
          fontSize = 14,
          fontFamily = "Open Sans Condensed",
          color = "on_surface",
          maxLines = 3,
        }),
      }),
      ui.column({ gap = 0, align = "end", width = TEMP_W, minHeight = ICON_SIZE, justify = "center" }, {
        ui.label({
          text = tempText(current.temp),
          fontSize = 30,
          fontFamily = "Adwaita Sans",
          fontWeight = "bold",
          color = "on_surface",
        }),
        ui.label({
          text = tempText(today.temp_day) .. " / " .. tempText(today.temp_night),
          fontSize = 11,
          fontFamily = "Adwaita Sans",
          color = "on_surface_variant",
        }),
      }),
    }),
  })
end

local function render()
  local hours, minutes, suffix = timeParts()
  local hourScale, minuteScale = 1, 1
  if animStart ~= nil then
    minuteScale = scale
    if animHours then
      hourScale = scale
    end
  end
  desktopWidget.render(ui.column({ width = BAR_W, gap = 0, align = "center" }, {
    ui.row({ width = 1, height = TOP_INSET }),
    ui.column({ width = BAR_W, gap = 8, align = "center" }, {
      ui.row({ gap = CARD_GAP, align = "center", justify = "center" }, {
        flipCard(hours, nil, hourScale),
        flipCard(minutes, suffix, minuteScale),
      }),
      weatherBar(),
    }),
  }))
end

local function startFlip(key)
  target = key
  animHours = string.sub(key, 1, 2) ~= string.sub(shown, 1, 2)
  animStart = noctalia.nowMs()
  scale = 1
  desktopWidget.setNeedsFrameTick(true)
end

local function refresh()
  if fetching then
    return
  end
  fetching = true
  local url = tostring(noctalia.getConfig("city_url") or "")
  if url == "" then
    url = "https://yandex.ru/pogoda/ru/moscow"
  end
  local script = (noctalia.pluginDir() or ".") .. "/fetch.py"
  local started = noctalia.runAsync({ "python3", script, url }, function(result)
    fetching = false
    lastFetchMs = noctalia.nowMs()
    if result == nil or result.exitCode ~= 0 then
      errorText = "нет связи"
      if result ~= nil then
        noctalia.log("htc-flip-clock: " .. tostring(result.stderr))
      end
      render()
      return
    end
    local ok, decoded = pcall(noctalia.json.decode, result.stdout)
    if not ok or decoded == nil then
      errorText = "ошибка данных"
      noctalia.log("htc-flip-clock: bad json")
      render()
      return
    end
    data = decoded
    errorText = nil
    render()
  end)
  if not started then
    fetching = false
    lastFetchMs = noctalia.nowMs()
    errorText = "не удалось запустить"
    render()
  end
end

function update()
  local key = os.date("%H:%M")
  if animStart == nil and key ~= shown then
    startFlip(key)
  end
  if noctalia.nowMs() - lastFetchMs >= refreshMs then
    refresh()
  end
end

function onFrameTick(_delta)
  if animStart == nil then
    return
  end
  local t = (noctalia.nowMs() - animStart) / ANIM_MS
  if t >= 0.5 then
    shown = target
  end
  if t >= 1 then
    animStart = nil
    scale = 1
    desktopWidget.setNeedsFrameTick(false)
    render()
    return
  end
  scale = t < 0.5 and (1 - 2 * t) or (2 * t - 1)
  render()
end

desktopWidget.setWantsSecondTicks(true)
render()
refresh()
