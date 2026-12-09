script_name("Arizona Taxi Helper Pro 2026")
script_author("AI Helper")
script_version("3.4")

require "lib.moonloader"
local ffi = require "ffi"
local inicfg = require "inicfg"
local vkeys = require "vkeys"

local has_imgui, imgui = pcall(require, "mimgui")
local has_enc, encoding = pcall(require, "encoding")
local has_ev, sampev = pcall(require, "samp.events")
if not has_ev then
    has_ev, sampev = pcall(require, "lib.samp.events")
end

if has_enc then
    encoding.default = "CP1251"
    u8 = encoding.UTF8
else
    u8 = function(str) return str end
end

local ini_file = "arizona_taxi_helper_v3.ini"

local default_cfg = {
    binds = {
        menu_key = 0x72,   -- F3
        jack_key = 0x58,   -- X (Ч)
        jack_cmd = "/domkrat"
    },
    overlay = {
        enabled = true,
        pos_x = 35,
        pos_y = 420,
        alpha = 0.88
    },
    crate_prices = {
        taxi = 320000,      -- Ларец таксиста
        premia = 280000,    -- Ларец с премией
        supercar = 650000,  -- Super Car Box / авто-ларцы
        custom = 1100000,   -- Ларец кастомных аксессуаров / редкие
        other = 400000      -- Прочие ларцы / ящики
    }
}

local cfg = inicfg.load(default_cfg, ini_file)

local is_ready = false
local active_tab = 1
local waiting_bind = nil

local menu_open = { [0] = false }
local overlay_enabled = { [0] = cfg.overlay.enabled }
local overlay_move = { [0] = false }
local overlay_alpha = { [0] = cfg.overlay.alpha }

local price_taxi_buf = { [0] = cfg.crate_prices.taxi }
local price_premia_buf = { [0] = cfg.crate_prices.premia }
local price_supercar_buf = { [0] = cfg.crate_prices.supercar }
local price_custom_buf = { [0] = cfg.crate_prices.custom }
local price_other_buf = { [0] = cfg.crate_prices.other }
local jack_cmd_buf = nil

if has_imgui then
    menu_open = imgui.new.bool(false)
    overlay_enabled = imgui.new.bool(cfg.overlay.enabled)
    overlay_move = imgui.new.bool(false)
    overlay_alpha = imgui.new.float(cfg.overlay.alpha)

    price_taxi_buf = imgui.new.int(cfg.crate_prices.taxi)
    price_premia_buf = imgui.new.int(cfg.crate_prices.premia)
    price_supercar_buf = imgui.new.int(cfg.crate_prices.supercar)
    price_custom_buf = imgui.new.int(cfg.crate_prices.custom)
    price_other_buf = imgui.new.int(cfg.crate_prices.other)

    jack_cmd_buf = imgui.new.char[32]()
    ffi.copy(jack_cmd_buf, tostring(cfg.binds.jack_cmd or "/domkrat"))
end

-- Строго статистика работы такси за сессию
local session_client_money = 0
local session_exp = 0
local session_orders = 0
local last_jack_time = 0

local crates_log = {
    taxi = 0,
    premia = 0,
    supercar = 0,
    custom = 0,
    other = 0
}
local last_crate_name = "-"

function getKeyName(vk)
    if not vk or vk == 0 then return "Не назначено" end
    local ok, name = pcall(vkeys.id_to_name, vk)
    if ok and name then return name end
    return "Key " .. tostring(vk)
end

function formatMoney(amount, show_plus)
    local sign = ""
    if amount < 0 then
        sign = "-"
    elseif amount > 0 and show_plus then
        sign = "+"
    end
    local formatted = tostring(math.abs(math.floor(amount)))
    while true do
        local k
        formatted, k = string.gsub(formatted, "^(-?%d+)(%d%d%d)", "%1.%2")
        if k == 0 then break end
    end
    return sign .. formatted .. "$"
end

function formatShortMoney(amount, show_plus)
    local abs_val = math.abs(amount)
    if abs_val < 1000000 then
        return formatMoney(amount, show_plus)
    end
    local sign = ""
    if amount < 0 then sign = "-" elseif amount > 0 and show_plus then sign = "+" end
    return string.format("%s%.2fкк$", sign, abs_val / 1000000)
end

function getTotalCratesCount()
    return crates_log.taxi + crates_log.premia + crates_log.supercar + crates_log.custom + crates_log.other
end

function getTotalCratesValue()
    return (crates_log.taxi * cfg.crate_prices.taxi)
        + (crates_log.premia * cfg.crate_prices.premia)
        + (crates_log.supercar * cfg.crate_prices.supercar)
        + (crates_log.custom * cfg.crate_prices.custom)
        + (crates_log.other * cfg.crate_prices.other)
end

function extractMoneyFromText(text)
    local clean = text:gsub("{%x%x%x%x%x%x}", "")
    local num_str = clean:match("%$([%d%.,]+)") or clean:match("([%d%.,]+)%s*%$")
    if not num_str then return nil end
    local digits = num_str:gsub("[^%d]", "")
    return tonumber(digits)
end

function detectAndAddCrate(lower_text, count)
    if lower_text:find("таксист") then
        crates_log.taxi = crates_log.taxi + count
        last_crate_name = "Ларец таксиста"
    elseif lower_text:find("преми") then
        crates_log.premia = crates_log.premia + count
        last_crate_name = "Ларец с премией"
    elseif lower_text:find("super car") or lower_text:find("супер кар") or lower_text:find("авто") then
        crates_log.supercar = crates_log.supercar + count
        last_crate_name = "Авто-ларец"
    elseif lower_text:find("кастом") or lower_text:find("аксессуар") or lower_text:find("олигарх") or lower_text:find("редк") then
        crates_log.custom = crates_log.custom + count
        last_crate_name = "Редкий ларец"
    else
        crates_log.other = crates_log.other + count
        last_crate_name = "Ларец / Ящик"
    end
end

if has_ev and type(sampev) == "table" then
    function sampev.onServerMessage(color, text)
        if type(text) ~= "string" then return end
        local lower = text:lower()

        local is_taxi_payment = (
            lower:find("доставили пассажира")
            or lower:find("довезли пассажира")
            or lower:find("оплатил проезд")
            or lower:find("за поездку")
            or lower:find("за доставку пассажира")
            or lower:find("чаевые")
            or (lower:find("такси") and (lower:find("заработали") or lower:find("получили")))
        )

        if is_taxi_payment then
            local earned = extractMoneyFromText(text)
            if earned and earned > 0 then
                session_client_money = session_client_money + earned
            end
            if not lower:find("чаевые") then
                session_orders = session_orders + 1
            end
        end

        if lower:find("навык таксиста") or (lower:find("такси") and (lower:find("опыт") or lower:find("exp"))) then
            local gained = text:match("%+(%d+)")
            if gained then
                session_exp = session_exp + tonumber(gained)
            elseif lower:find("повышен") or lower:find("увеличился") then
                session_exp = session_exp + 1
            end
        end

        if (lower:find("получили") or lower:find("выпал") or lower:find("добавлен") or lower:find("выдали") or lower:find("нашли"))
            and (lower:find("ларец") or lower:find("ящик") or lower:find("box")) then
            local count = text:match("%((%d+) шт%)") or text:match("x(%d+)") or text:match("(%d+) шт")
            detectAndAddCrate(lower, count and tonumber(count) or 1)
        end
    end
end

if has_imgui then
    local function apply2026Theme()
        imgui.SwitchContext()
        local style = imgui.GetStyle()
        local colors = style.Colors
        local clr = imgui.Col
        local ImVec4 = imgui.ImVec4

        style.WindowRounding = 14.0
        style.ChildRounding = 10.0
        style.FrameRounding = 8.0
        style.GrabRounding = 8.0
        style.PopupRounding = 10.0
        style.ScrollbarRounding = 8.0
        style.ScrollbarSize = 10.0
        style.WindowBorderSize = 1.0
        style.ChildBorderSize = 1.0
        style.WindowPadding = imgui.ImVec2(16, 14)
        style.ItemSpacing = imgui.ImVec2(10, 8)

        colors[clr.Text] = ImVec4(0.96, 0.97, 0.99, 1.00)
        colors[clr.TextDisabled] = ImVec4(0.52, 0.56, 0.64, 1.00)
        colors[clr.WindowBg] = ImVec4(0.06, 0.07, 0.09, 0.97)
        colors[clr.ChildBg] = ImVec4(0.09, 0.10, 0.13, 0.95)
        colors[clr.Border] = ImVec4(0.20, 0.22, 0.28, 0.55)
        colors[clr.FrameBg] = ImVec4(0.13, 0.15, 0.19, 1.00)
        colors[clr.FrameBgHovered] = ImVec4(0.18, 0.21, 0.27, 1.00)
        colors[clr.FrameBgActive] = ImVec4(0.23, 0.27, 0.35, 1.00)
        colors[clr.TitleBg] = ImVec4(0.06, 0.07, 0.09, 1.00)
        colors[clr.TitleBgActive] = ImVec4(0.08, 0.09, 0.12, 1.00)
        colors[clr.Button] = ImVec4(0.14, 0.16, 0.21, 1.00)
        colors[clr.ButtonHovered] = ImVec4(0.21, 0.24, 0.31, 1.00)
        colors[clr.ButtonActive] = ImVec4(0.96, 0.72, 0.16, 1.00)
        colors[clr.CheckMark] = ImVec4(0.96, 0.72, 0.16, 1.00)
        colors[clr.SliderGrab] = ImVec4(0.96, 0.72, 0.16, 1.00)
        colors[clr.SliderGrabActive] = ImVec4(1.00, 0.82, 0.32, 1.00)
        colors[clr.Separator] = ImVec4(0.18, 0.20, 0.26, 0.60)
        colors[clr.ScrollbarBg] = ImVec4(0.07, 0.08, 0.10, 0.50)
        colors[clr.ScrollbarGrab] = ImVec4(0.22, 0.25, 0.32, 0.80)
    end

    imgui.OnInitialize(function()
        imgui.GetIO().IniFilename = nil
        apply2026Theme()
    end)

    local function drawNavPill(id, label, width)
        local active = (active_tab == id)
        if active then
            imgui.PushStyleColor(imgui.Col.Button, imgui.ImVec4(0.96, 0.72, 0.16, 1.00))
            imgui.PushStyleColor(imgui.Col.ButtonHovered, imgui.ImVec4(0.99, 0.78, 0.26, 1.00))
            imgui.PushStyleColor(imgui.Col.Text, imgui.ImVec4(0.05, 0.06, 0.08, 1.00))
        else
            imgui.PushStyleColor(imgui.Col.Button, imgui.ImVec4(0.12, 0.13, 0.17, 1.00))
            imgui.PushStyleColor(imgui.Col.ButtonHovered, imgui.ImVec4(0.18, 0.20, 0.26, 1.00))
            imgui.PushStyleColor(imgui.Col.Text, imgui.ImVec4(0.75, 0.78, 0.84, 1.00))
        end

        if imgui.Button(u8(label), imgui.ImVec2(width, 32)) then
            active_tab = id
            waiting_bind = nil
        end
        imgui.PopStyleColor(3)
    end

    local function drawCleanStatRow(label, value_u8, color_vec4)
        imgui.TextColored(imgui.ImVec4(0.58, 0.62, 0.70, 1.00), u8(label))
        local text_w = imgui.CalcTextSize(value_u8).x
        imgui.SameLine(imgui.GetWindowWidth() - text_w - 14)
        imgui.TextColored(color_vec4, value_u8)
    end

    -- ПЛАВАЮЩЕЕ ОКНО (ОВЕРЛЕЙ)
    imgui.OnFrame(
        function()
            if not is_ready or not overlay_enabled[0] then return false end
            if not isSampAvailable() or isPauseMenuActive() then return false end
            local ok, spawned = pcall(sampIsLocalPlayerSpawned)
            return ok and spawned
        end,
        function(player)
            player.HideCursor = not overlay_move[0]

            imgui.SetNextWindowPos(imgui.ImVec2(cfg.overlay.pos_x, cfg.overlay.pos_y), imgui.Cond.FirstUseEver)
            imgui.SetNextWindowSize(imgui.ImVec2(252, 146), imgui.Cond.Always)

            local flags = imgui.WindowFlags.NoTitleBar
                + imgui.WindowFlags.NoResize
                + imgui.WindowFlags.NoScrollbar
                + imgui.WindowFlags.NoSavedSettings

            if not overlay_move[0] then
                flags = flags + imgui.WindowFlags.NoMove + imgui.WindowFlags.NoInputs
            end

            imgui.PushStyleColor(imgui.Col.WindowBg, imgui.ImVec4(0.06, 0.07, 0.09, cfg.overlay.alpha))
            imgui.PushStyleColor(imgui.Col.Border, imgui.ImVec4(0.96, 0.72, 0.16, overlay_move[0] and 0.95 or 0.30))

            if imgui.Begin("##TaxiOverlay2026", nil, flags) then
                local p = imgui.GetWindowPos()
                local sz = imgui.GetWindowSize()
                local dl = imgui.GetWindowDrawList()

                dl:AddRectFilled(
                    imgui.ImVec2(p.x, p.y + 12),
                    imgui.ImVec2(p.x + 3, p.y + sz.y - 12),
                    imgui.ColorConvertFloat4ToU32(imgui.ImVec4(0.96, 0.72, 0.16, 0.95)),
                    2.0
                )

                local title_txt = overlay_move[0] and "ПЕРЕМЕЩЕНИЕ ОКНА" or "TAXI HUD | СЕССИЯ"
                imgui.TextColored(imgui.ImVec4(0.96, 0.74, 0.18, 1.00), u8(title_txt))
                imgui.Spacing()

                local crates_cnt = getTotalCratesCount()
                local crates_val = getTotalCratesValue()
                local total_profit = session_client_money + crates_val

                drawCleanStatRow("Прибыль (итого)", u8(formatShortMoney(total_profit, true)), imgui.ImVec4(0.28, 0.86, 0.52, 1.00))
                drawCleanStatRow("С клиентов", u8(formatShortMoney(session_client_money, true)), imgui.ImVec4(0.86, 0.89, 0.94, 1.00))
                drawCleanStatRow("Опыт навыка", u8(tostring(session_exp) .. " EXP"), imgui.ImVec4(0.36, 0.80, 0.98, 1.00))

                local crate_label = string.format("%d шт (%s)", crates_cnt, formatShortMoney(crates_val, false))
                drawCleanStatRow("Ларцы", u8(crate_label), imgui.ImVec4(0.98, 0.78, 0.28, 1.00))

                if overlay_move[0] then
                    local cur_pos = imgui.GetWindowPos()
                    if cur_pos.x ~= cfg.overlay.pos_x or cur_pos.y ~= cfg.overlay.pos_y then
                        cfg.overlay.pos_x = cur_pos.x
                        cfg.overlay.pos_y = cur_pos.y
                        inicfg.save(cfg, ini_file)
                    end
                end
            end
            imgui.End()
            imgui.PopStyleColor(2)
        end
    )

    -- ГЛАВНОЕ ОКНО МЕНЮ
    imgui.OnFrame(
        function() return is_ready and menu_open[0] end,
        function(player)
            local res_x, res_y = getScreenResolution()
            imgui.SetNextWindowPos(imgui.ImVec2(res_x / 2, res_y / 2), imgui.Cond.FirstUseEver, imgui.ImVec2(0.5, 0.5))
            imgui.SetNextWindowSize(imgui.ImVec2(540, 460), imgui.Cond.Always)

            if imgui.Begin(u8("TAXI HELPER PRO | ARIZONA RP 2026"), menu_open, imgui.WindowFlags.NoResize + imgui.WindowFlags.NoCollapse) then
                drawNavPill(1, "1. Бинды и HUD", 162)
                imgui.SameLine()
                drawNavPill(2, "2. Гайд и Бонусы", 162)
                imgui.SameLine()
                drawNavPill(3, "3. Сессия и Ларцы", 162)

                imgui.Spacing()

                -- ВКЛАДКА 1
                if active_tab == 1 then
                    imgui.BeginChild("##card_binds", imgui.ImVec2(0, 185), true)
                    imgui.TextColored(imgui.ImVec4(0.96, 0.74, 0.18, 1.0), u8("ГОРЯЧИЕ КЛАВИШИ"))
                    imgui.Spacing()

                    imgui.Text(u8"Открытие / закрытие меню:")
                    imgui.SameLine(250)
                    local menu_btn = (waiting_bind == "menu") and "Нажмите клавишу..." or getKeyName(cfg.binds.menu_key)
                    if imgui.Button(u8(menu_btn) .. "##b_menu", imgui.ImVec2(220, 28)) then
                        waiting_bind = "menu"
                    end

                    imgui.Spacing()

                    imgui.Text(u8"Использование домкрата:")
                    imgui.SameLine(250)
                    local jack_btn = (waiting_bind == "jack") and "Нажмите клавишу..." or getKeyName(cfg.binds.jack_key)
                    if imgui.Button(u8(jack_btn) .. "##b_jack", imgui.ImVec2(145, 28)) then
                        waiting_bind = "jack"
                    end
                    imgui.SameLine()
                    if imgui.Button(u8("Тест"), imgui.ImVec2(67, 28)) then
                        sampSendChat(cfg.binds.jack_cmd)
                    end

                    imgui.Spacing()
                    imgui.TextColored(imgui.ImVec4(0.58, 0.62, 0.70, 1.0), u8("Команда домкрата в чат:"))
                    imgui.SameLine(250)
                    imgui.PushItemWidth(220)
                    if imgui.InputText("##jack_cmd_in", jack_cmd_buf, 32) then
                        cfg.binds.jack_cmd = ffi.string(jack_cmd_buf)
                        inicfg.save(cfg, ini_file)
                    end
                    imgui.PopItemWidth()
                    imgui.EndChild()

                    imgui.Spacing()

                    imgui.BeginChild("##card_hud", imgui.ImVec2(0, 172), true)
                    imgui.TextColored(imgui.ImVec4(0.96, 0.74, 0.18, 1.0), u8("НАСТРОЙКА ПЛАВАЮЩЕГО ОКНА (HUD)"))
                    imgui.Spacing()

                    if imgui.Checkbox(u8("Включить плавающее окно на экране"), overlay_enabled) then
                        cfg.overlay.enabled = overlay_enabled[0]
                        inicfg.save(cfg, ini_file)
                    end

                    imgui.Checkbox(u8("Режим перетаскивания окна мышкой"), overlay_move)

                    imgui.Spacing()
                    imgui.Text(u8"Прозрачность фона:")
                    imgui.SameLine(250)
                    imgui.PushItemWidth(220)
                    if imgui.SliderFloat("##hud_alpha", overlay_alpha, 0.25, 1.00, "%.2f") then
                        cfg.overlay.alpha = overlay_alpha[0]
                        inicfg.save(cfg, ini_file)
                    end
                    imgui.PopItemWidth()
                    imgui.EndChild()

                -- ВКЛАДКА 2
                elseif active_tab == 2 then
                    imgui.BeginChild("##card_guide", imgui.ImVec2(0, 368), true)

                    imgui.TextColored(imgui.ImVec4(0.96, 0.74, 0.18, 1.0), u8("БОНУСЫ К ЗАРПЛАТЕ ТАКСИСТА (2026)"))
                    imgui.Spacing()
                    imgui.TextWrapped(u8"- Аксессуары на +% к ЗП: Коса даёт около +40% к зарплате таксиста, Жабка рыбака — +15%. Эти баффы суммируются с семейными и VIP-бонусами.")
                    imgui.TextWrapped(u8"- Скины и охранники: скин Влада Дракулы и профильные спутники (охранники с характеристикой +% к зарплате на работах центра занятости) заметно бустят каждый заказ.")
                    imgui.TextWrapped(u8"- Улучшения семьи и VIP: прокачанный семейный бренд/галочка + статус Diamond / Titan / Premium увеличивают итоговую выплату и шанс выпадения ларцов.")
                    imgui.TextWrapped(u8"- Экономия на расходах: налог на транспорт убран, на бывших платных парковках можно бесплатно спавнить личный или арендованный кар, а заправка рабочего такси в 2 раза дешевле.")

                    imgui.Spacing()
                    imgui.Separator()
                    imgui.Spacing()

                    imgui.TextColored(imgui.ImVec4(0.36, 0.80, 0.98, 1.0), u8("МЕХАНИКИ РАБОТЫ И ПРОКАЧКА НАВЫКА"))
                    imgui.Spacing()
                    imgui.TextWrapped(u8"- 50 уровней навыка: максимальный уровень таксиста расширен до 50. С ростом уровня растёт ставка за километр, открываются элитные тарифы и увеличивается шанс дропа ларцов.")
                    imgui.TextWrapped(u8"- Осторожно с ботами: не затягивай маршрут и не кружи на месте. Если везти бота слишком долго, заказ сорвётся, а пассажир выйдет и откроет огонь из Desert Eagle.")
                    imgui.TextWrapped(u8"- Быстрый фарм ларцов: короткие и средние заказы по городу закрываются быстрее всего — за час активной смены падает несколько ларцов таксиста / с премией.")
                    imgui.EndChild()

                -- ВКЛАДКА 3
                elseif active_tab == 3 then
                    local crates_cnt = getTotalCratesCount()
                    local crates_val = getTotalCratesValue()
                    local total_profit = session_client_money + crates_val

                    imgui.BeginChild("##card_stats_top", imgui.ImVec2(0, 148), true)
                    imgui.TextColored(imgui.ImVec4(0.96, 0.74, 0.18, 1.0), u8("ПРИБЫЛЬ ЗА СЕССИЮ (КЛИЕНТЫ + ЛАРЦЫ)"))
                    imgui.Spacing()

                    drawCleanStatRow("Общая прибыль таксиста:", u8(formatMoney(total_profit, true)), imgui.ImVec4(0.28, 0.86, 0.52, 1.0))
                    drawCleanStatRow("Получено от клиентов (оплата + чай):", u8(formatMoney(session_client_money, true)), imgui.ImVec4(0.88, 0.90, 0.95, 1.0))
                    drawCleanStatRow("Выпало ларцов за сессию:", u8(string.format("%d шт (~%s)", crates_cnt, formatMoney(crates_val, false))), imgui.ImVec4(0.98, 0.78, 0.28, 1.0))
                    drawCleanStatRow("Опыт навыка / Выполнено заказов:", u8(string.format("%d EXP | %d зак.", session_exp, session_orders)), imgui.ImVec4(0.36, 0.80, 0.98, 1.0))
                    imgui.EndChild()

                    imgui.Spacing()

                    imgui.BeginChild("##card_crates_cfg", imgui.ImVec2(0, 210), true)
                    imgui.TextColored(imgui.ImVec4(0.96, 0.74, 0.18, 1.0), u8("СРЕДНИЕ ЦЕНЫ ЛАРЦОВ (АВТО-ДОБАВЛЕНИЕ)"))
                    imgui.TextColored(imgui.ImVec4(0.55, 0.59, 0.67, 1.0), u8("Последний дроп: " .. last_crate_name))
                    imgui.Spacing()

                    imgui.PushItemWidth(135)
                    imgui.Text(u8("Ларец таксиста (" .. crates_log.taxi .. " шт):"))
                    imgui.SameLine(280)
                    if imgui.InputInt("##p_taxi", price_taxi_buf, 25000, 100000) then
                        cfg.crate_prices.taxi = math.max(0, price_taxi_buf[0])
                        inicfg.save(cfg, ini_file)
                    end

                    imgui.Text(u8("Ларец с премией (" .. crates_log.premia .. " шт):"))
                    imgui.SameLine(280)
                    if imgui.InputInt("##p_prem", price_premia_buf, 25000, 100000) then
                        cfg.crate_prices.premia = math.max(0, price_premia_buf[0])
                        inicfg.save(cfg, ini_file)
                    end

                    imgui.Text(u8("Авто / Super Car (" .. crates_log.supercar .. " шт):"))
                    imgui.SameLine(280)
                    if imgui.InputInt("##p_car", price_supercar_buf, 50000, 200000) then
                        cfg.crate_prices.supercar = math.max(0, price_supercar_buf[0])
                        inicfg.save(cfg, ini_file)
                    end

                    imgui.Text(u8("Редкие / Кастом (" .. crates_log.custom .. " шт):"))
                    imgui.SameLine(280)
                    if imgui.InputInt("##p_cust", price_custom_buf, 100000, 500000) then
                        cfg.crate_prices.custom = math.max(0, price_custom_buf[0])
                        inicfg.save(cfg, ini_file)
                    end
                    imgui.PopItemWidth()

                    imgui.Spacing()
                    if imgui.Button(u8("Сбросить статистику сессии"), imgui.ImVec2(230, 28)) then
                        session_client_money = 0
                        session_exp, session_orders = 0, 0
                        crates_log = { taxi = 0, premia = 0, supercar = 0, custom = 0, other = 0 }
                        last_crate_name = "-"
                    end
                    imgui.EndChild()
                end
            end
            imgui.End()
        end
    )
end

addEventHandler("onWindowMessage", function(msg, wparam, lparam)
    if is_ready and waiting_bind and (msg == 0x0100 or msg == 0x0104) then
        if wparam == 0x1B then
            waiting_bind = nil
            consumeWindowMessage(true, true)
            return
        end

        if waiting_bind == "menu" then
            cfg.binds.menu_key = wparam
            inicfg.save(cfg, ini_file)
            sampAddChatMessage("{FACC15}[TaxiHelper]{FFFFFF} Кнопка меню: {38BDF8}" .. getKeyName(wparam), -1)
        elseif waiting_bind == "jack" then
            cfg.binds.jack_key = wparam
            inicfg.save(cfg, ini_file)
            sampAddChatMessage("{FACC15}[TaxiHelper]{FFFFFF} Кнопка домкрата: {38BDF8}" .. getKeyName(wparam), -1)
        end

        waiting_bind = nil
        consumeWindowMessage(true, true)
    end
end)

function main()
    if not isSampLoaded() or not isSampfuncsLoaded() then return end
    while not isSampAvailable() do wait(200) end

    wait(3000)
    is_ready = true

    sampAddChatMessage("{FACC15}[TaxiHelper 3.4]{FFFFFF} Загружен! Меню: {38BDF8}/taxi{FFFFFF} (" .. getKeyName(cfg.binds.menu_key) .. ") | HUD: {38BDF8}/taxihud", -1)

    sampRegisterChatCommand("taxi", function()
        if has_imgui then
            menu_open[0] = not menu_open[0]
        end
    end)

    sampRegisterChatCommand("taxihud", function()
        overlay_enabled[0] = not overlay_enabled[0]
        cfg.overlay.enabled = overlay_enabled[0]
        inicfg.save(cfg, ini_file)
        sampAddChatMessage("{FACC15}[TaxiHelper]{FFFFFF} Плавающий HUD: " .. (overlay_enabled[0] and "{4ADE80}ВКЛ" or "{F87171}ВЫКЛ"), -1)
    end)

    while true do
        wait(0)

        local ok, spawned = pcall(sampIsLocalPlayerSpawned)
        if ok and spawned then
            if not sampIsChatInputActive() and not sampIsDialogActive() and not isPauseMenuActive() and not waiting_bind then
                if cfg.binds.menu_key ~= 0 and isKeyJustPressed(cfg.binds.menu_key) and has_imgui then
                    menu_open[0] = not menu_open[0]
                end

                if cfg.binds.jack_key ~= 0 and isKeyJustPressed(cfg.binds.jack_key) then
                    if os.clock() - last_jack_time > 1.2 then
                        last_jack_time = os.clock()
                        sampSendChat(cfg.binds.jack_cmd)
                    end
                end
            end
        end
    end
end