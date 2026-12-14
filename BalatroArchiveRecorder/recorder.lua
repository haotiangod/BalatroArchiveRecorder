local storage = require("balatro_archive_recorder.storage")
local codec = require("balatro_archive_recorder.codec")
local recorder = {}
local purchase_stats_cache
local run_state

local win_saved_id = nil
local CURRENT_KEY = "balatro_run_archive_current"
local ARCHIVE_VERSION = 2
local RECORD_DEPTH = 8
-- A blind normally gives 4 hands + 3 discards; 40 leaves room for mods that hand out more.
local MAX_HAND_PLAYS_PER_BLIND = 40
-- Warn once per blind if a shop produces far more actions than expected. A normal blind is under
-- 30; 200 costs about 17 KB and 400 constants, still harmless -- the point is to catch a mod that
-- runs away, not to throttle anything.
local SHOP_ITEM_WARN = 200
local warned_nodes = setmetatable({}, {__mode = "k"})
local MAX_FINAL_CARDS = 140
local function now_text()
    if os and os.date then
        local ok, result = pcall(os.date, "%Y-%m-%d %H:%M")
        if ok and result then return result end
    end
    return "Unknown time"
end

local function plain_copy(value, depth)
    depth = depth or 0
    if depth > RECORD_DEPTH then return nil end
    if type(value) ~= "table" then return value end

    local out = {}
    for k, v in pairs(value) do
        if type(k) ~= "table" and type(v) ~= "function" and type(v) ~= "userdata" and type(v) ~= "thread" then
            out[k] = plain_copy(v, depth + 1)
        end
    end
    return out
end

local function edition_key(card)
    if not card or type(card.edition) ~= "table" then return nil end
    if card.edition.negative then return "negative" end
    if card.edition.polychrome then return "polychrome" end
    if card.edition.holo then return "holo" end
    if card.edition.foil then return "foil" end
    return nil
end

local function center_data(card)
    local center = card and card.config and card.config.center or nil
    if not center then return nil, nil, nil end
    return center.key or card.config.center_key, center.set or (card.ability and card.ability.set), center.name or card.ability and card.ability.name
end

local function card_save_data(card)
    if not card or type(card.save) ~= "function" then return nil end
    local ok, saved = pcall(function() return card:save() end)
    if ok and type(saved) == "table" then
        return plain_copy(saved)
    end
    return nil
end

local function card_key_data(card)
    if not card then return nil end
    local card_key = card.config and card.config.card_key or nil
    local front = card.config and card.config.card or nil
    if (not card_key or not (G.P_CARDS and G.P_CARDS[card_key])) and G.P_CARDS and front then
        for key, value in pairs(G.P_CARDS) do
            if value == front then
                card_key = key
                break
            end
        end
    end
    if (not card_key or not (G.P_CARDS and G.P_CARDS[card_key])) and G.P_CARDS and card.base then
        for key, value in pairs(G.P_CARDS) do
            if value and value.suit == card.base.suit and value.value == card.base.value then
                card_key = key
                break
            end
        end
    end
    if (not card_key or not (G.P_CARDS and G.P_CARDS[card_key])) and SMODS and SMODS.Suits and SMODS.Ranks and card.base then
        local suit = SMODS.Suits[card.base.suit]
        local rank = SMODS.Ranks[card.base.value]
        if suit and rank and suit.card_key and rank.card_key then
            card_key = suit.card_key .. "_" .. rank.card_key
        end
    end
    return card_key
end

local function card_data(card)
    if not card then return { fallback = "?" } end

    local key, set, fallback = center_data(card)
    local data = {
        key = key,
        center_key = key,
        set = set,
        fallback = fallback,
        card_key = card_key_data(card),
        card_state = card_save_data(card),
        seal = card.seal,
        edition = edition_key(card)
    }

    if card.base then
        data.base = plain_copy(card.base)
        data.rank = card.base.value or card.base.id
        data.suit = card.base.suit
    end

    if set == "Enhanced" or (key and key ~= "c_base" and key ~= "m_base" and key ~= "Base") then
        data.enhancement_key = key
        data.enhancement_set = set
        data.enhancement_name = fallback
    end

    return data
end

local function area_cards(area, limit)
    local cards = {}
    if not area or type(area.cards) ~= "table" then return cards, 0 end
    local total = #area.cards
    for i = 1, math.min(total, limit or total) do
        cards[#cards + 1] = card_data(area.cards[i])
    end
    return cards, total
end

local function playing_cards(limit)
    local cards = {}
    local source = G and G.playing_cards or nil
    if type(source) ~= "table" then return cards, 0 end
    for i = 1, math.min(#source, limit or #source) do
        cards[#cards + 1] = card_data(source[i])
    end
    return cards, #source
end

local function current_ante()
    return G and G.GAME and G.GAME.round_resets and G.GAME.round_resets.ante or nil
end

local function current_round()
    return G and G.GAME and G.GAME.round or nil
end

local function blind_data()
    local blind = G and G.GAME and G.GAME.blind or nil
    if not blind then return nil, nil, nil end
    local config = blind.config and blind.config.blind or nil
    return config and config.key or nil, config and config.name or blind.name, blind.name
end

local function selected_back_data()
    if not G or not G.GAME then return nil, nil, nil end
    local center = G.GAME.selected_back_key or (G.GAME.selected_back and G.GAME.selected_back.effect and G.GAME.selected_back.effect.center)
    if center then
        return center.key, center.set or "Back", center.name or G.GAME.selected_back and G.GAME.selected_back.name
    end
    if G.GAME.selected_back then
        return nil, "Back", G.GAME.selected_back.name
    end
    return nil, "Back", nil
end

local function current_run_record()
    if not G or not G.GAME then return nil end
    local current = G.GAME[CURRENT_KEY]
    if type(current) ~= "table" then return nil end
    return current
end

local function state_for(run)
    if not run_state or run_state.run ~= run then
        run_state = {run = run, archive_from = 1, checkpoint_from = 1, nodes = {}}
    end
    return run_state
end

local function mark_changed(run, ordinal)
    local state = state_for(run)
    state.dirty = true
    state.checkpoint = nil
    if ordinal then
        state.archive_from = math.min(state.archive_from, ordinal)
        state.checkpoint_from = math.min(state.checkpoint_from, ordinal)
    end
end

local function upsert_run(run)
    if not run or not run.id then return end
    local state = run == current_run_record() and state_for(run)
    local ok, err = pcall(storage.save, run, state and state.archive_from, RECORD_DEPTH)
    if not ok then
        print("[ArchiveRecorder] Save failed: " .. tostring(err))
    end
    if state then
        state.dirty = not ok
        if ok then state.archive_from = math.huge end
    end
    return ok
end

local function furthest_node(run)
    local best
    for _, node in ipairs(run.nodes or {}) do
        local ante = tonumber(node.ante) or 0
        local slot = tonumber(node.slot) or 0
        local best_ante = best and (tonumber(best.ante) or 0) or -1
        local best_slot = best and (tonumber(best.slot) or 0) or -1
        if ante > best_ante or (ante == best_ante and slot > best_slot) then best = node end
    end
    return best
end

-- An abandoned run never reached snapshot_final_state, so its final_* fields still hold the values
-- written at run start (ante 1, round 0, no money) and the overview reads like a one-blind run.
-- Fill them from the furthest node instead. Only used for runs that were still in progress, so a
-- real finish is never overwritten.
local function backfill_final_from_nodes(full)
    local node = furthest_node(full)
    if not node then return end
    local ante = tonumber(node.ante)
    local slot = tonumber(node.slot)
    if ante and (tonumber(full.final_ante) or 0) < ante then full.final_ante = ante end
    if ante and slot then
        local round = ((ante - 1) * 3) + slot
        if (tonumber(full.final_round) or 0) < round then full.final_round = round end
    end
    if (not full.blind_key or full.blind_key == "") and node.blind_key then full.blind_key = node.blind_key end
    if (not full.blind_name or full.blind_name == "") and node.blind_name then full.blind_name = node.blind_name end
    if (not full.blind_fallback or full.blind_fallback == "") and node.blind_fallback then full.blind_fallback = node.blind_fallback end
    if full.final_money == nil and node.dollars ~= nil then full.final_money = node.dollars end
    if full.hands_left == nil and node.hands_left ~= nil then full.hands_left = node.hands_left end
    if full.discards_left == nil and node.discards_left ~= nil then full.discards_left = node.discards_left end
end

-- Balatro keeps a single save slot, so a run that was still open when a new one starts can never be
-- resumed. Its result is not a loss: mark it unknown, stamp the end time and flush it, so the streak
-- counter sees a break instead of silently skipping it.
local function abandon_open_runs(a)
    for _, entry in ipairs(a.runs) do
        if entry.status == "in_progress" then
            local full = storage.load(entry.id)
            if full then
                local stamp = now_text()
                backfill_final_from_nodes(full)
                full.status, full.result = "abandoned", "abandoned"
                -- 没进过任何盲注（没有节点）的局是刷开局时的纯重开，只在界面上默认隐藏；
                -- 选过/跳过盲注的局仍按弃局处理。这个字段只补充，不改变原来的 abandoned 结果。
                full.unplayed = type(full.nodes) ~= "table" or #full.nodes == 0
                full.finished_at, full.updated_at = full.finished_at or stamp, stamp
                upsert_run(full)
            end
        end
    end
end

local function create_new_run_record()
    win_saved_id = nil
    local a = storage.index()
    if not a or not G or not G.GAME then return nil end
    abandon_open_runs(a)
    a = storage.index()

    local deck_key, deck_set, deck_name = selected_back_data()
    local blind_key, blind_name, blind_fallback = blind_data()
    local id = a.next_id or 1

    local current = {
        version = ARCHIVE_VERSION,
        id = id,
        status = "in_progress",
        result = "in_progress",
        started_at = now_text(),
        updated_at = now_text(),
        -- Baselines for the shop counters. They must start at zero: capture_shop subtracts the
        -- previous value, and seeding them from the first reading would swallow the first shop.
        last_rerolls = 0,
        last_purchased = 0,
        last_vouchers = {},
        deck_key = deck_key,
        deck_set = deck_set or "Back",
        deck_name = deck_name,
        stake = G.GAME.stake,
        seed = G.GAME.pseudorandom and G.GAME.pseudorandom.seed or nil,
        seeded = G.GAME.seeded and true or false,
        challenge = G.GAME.challenge,
        start_ante = current_ante(),
        final_ante = current_ante(),
        final_round = current_round(),
        blind_key = blind_key,
        blind_name = blind_name,
        blind_fallback = blind_fallback,
        best_hand_score = 0,
        hands = {}
    }

    G.GAME[CURRENT_KEY] = current
    upsert_run(current)
    return current
end

local function ensure_current_run()
    return current_run_record() or create_new_run_record()
end

-- Keep the checkpoint self-contained so continuing or rewinding restores the
-- history at that save point. Balatro compiles its save, so use one string.
local function decode_checkpoint(value)
    if type(value) == "table" then return value end
    if type(value) ~= "string" then return end
    local ok, decoded = pcall(function()
        return codec.decode(love.data.decompress("string", "zlib",
            love.data.decode("string", "base64", value)))
    end)
    if ok then return decoded end
end

-- Picking a card out of an opened booster runs through use_card too, but the card is not a
-- consumable, so it needs its own flag to be told apart from buying or using something.
-- Steamodded opens every registered pack with its own state (globals.lua: SMODS_BOOSTER_OPENED =
-- 999, set in card.lua when the pack is opened), so the five vanilla states alone never match and
-- a picked Joker would fall through every branch of the use_card hook unrecorded.
local function in_pack_state()
    local state = G and G.STATE
    local states = G and G.STATES
    if not state or not states then return false end
    return state == states.TAROT_PACK or state == states.PLANET_PACK or state == states.SPECTRAL_PACK
        or state == states.STANDARD_PACK or state == states.BUFFOON_PACK
        or state == states.SMODS_BOOSTER_OPENED
end

-- Every action is written straight onto the blind it belongs to. The rule is positional: a blind
-- owns itself plus the shop that follows it, which is exactly nodes[#nodes] until the next
-- begin_blind() opens a new one. So the target is known the moment the action happens and nothing
-- has to be buffered, sliced by a cursor, or re-mapped when an old event is trimmed.
--
-- One consequence worth knowing:
--   * The node is opened at the start of the blind, so a consumable used during the fight and a
--     card bought in the shop that follows both land on the same node -- which is the whole point.
local function append_event(kind, card, extra)
    local current = ensure_current_run()
    if not current then return end
    local nodes = current.nodes
    if type(nodes) ~= "table" or #nodes == 0 then return end

    local node = nodes[#nodes]
    mark_changed(current, #nodes)
    node.shop = node.shop or { packs = 0, purchased = 0, rerolls = 0, vouchers = {} }
    node.shop.items = node.shop.items or {}

    local data = card and card_data(card) or nil
    local entry = {
        kind = kind,
        name = (data and data.fallback) or (data and data.key) or "?",
        key = data and data.key,
        set = data and data.set
    }
    -- A consumable can be used mid-fight or in the shop. The old code filed both under the shop;
    -- record which phase it happened in so the detail page can split them. A pack's "gain" is
    -- delayed and may land after the state changed, so it inherits the phase of its "use".
    local phase = (G and G.STATES and G.STATE == G.STATES.SHOP) and "shop" or "play"
    local last = node.shop.items[#node.shop.items]
    -- A consumable spent straight out of a pack lands right after that pack's "use" row (see the
    -- use_card hook), so it belongs to the pack's phase instead of whatever state the pack screen
    -- reports (a pack state, or BLIND_SELECT for a tag-given pack).
    if kind == "use" and last and last.kind == "use" and last.set == "Booster" then
        phase = last.phase or phase
    end
    if kind == "gain" and extra ~= "tag" then
        -- Two sources, two targets. "pack" is a card taken out of an opened pack: it belongs to
        -- the nearest Booster row, skipping any "use" row the same pack produced (a consumable
        -- spent inside the pack is listed between them). "spawn" is what a card creates when it is
        -- used (Emperor -> tarots, Judgement -> Joker, Soul -> legendary): it belongs to the
        -- nearest use row. Without this split the second card of a Mega pack was filed under the
        -- first card's "use" row.
        local target = nil
        if extra == "pack" then
            for i = #node.shop.items, 1, -1 do
                local item = node.shop.items[i]
                if item.kind == "use" and item.set == "Booster" then
                    target = item
                    break
                end
            end
        elseif last and last.kind == "use" then
            target = last
        end
        if target then
            entry.phase = target.phase or phase
            target.gained = target.gained or {}
            target.gained[#target.gained + 1] = entry
        else
            entry.phase = phase
            node.shop.items[#node.shop.items + 1] = entry
        end
    elseif kind == "skip" and last and last.kind == "use" and last.set == "Booster" then
        -- Skipping closes the pack that is already on the list, so hang the result on that row:
        -- it renders as "Jumbo Buffoon Pack -> Skipped" and inherits the pack's shop phase. As a
        -- row of its own it would carry phase = play (G.STATE is a pack state, not SHOP) and end
        -- up under "during the blind" instead of next to its pack.
        last.skipped = true
    else
        entry.phase = phase
        node.shop.items[#node.shop.items + 1] = entry
    end
    local count = #node.shop.items
    if count > SHOP_ITEM_WARN and not warned_nodes[node] then
        warned_nodes[node] = true
        print(string.format("[RunArchive] shop actions high: run %s blind %s = %d items",
            tostring(current.id), tostring(node.label), count))
    end
    current.updated_at = now_text()
end

-- === tarot spawn: Judgement / The Soul / Emperor / High Priestess / The Fool ===
-- Read straight out of vanilla card.lua: every one of these spawns through create_card(), inside a
-- delayed E_MANAGER event (delay 0.4), and each call carries its own key_append:
--   Judgement 'jud' | The Soul 'sou' | Emperor 'emp' | High Priestess 'pri' | The Fool 'fool'
-- That is a far better hook than watching the area and diffing it: the argument names the source,
-- so nothing else can be caught by accident, and the card handed back is the real object (already
-- add_to_deck()'d and emplaced by the time the event returns).
-- Every key_append vanilla uses when a Joker creates a Tarot or Spectral card (card.lua):
--   fool 1698 The Fool      emp/pri 1727 Emperor / High Priestess
--   jud/sou 1739 Judgement / The Soul
--   8ba 2632+3515 8 Ball          hal 2710  Hallucination (on opening a pack)
--   car 2942  Cartomancer        sixth 3013 Sixth Sense
--   vag 4168  Vagabond           sup 4192   Superposition
--   sea 4212  Seance
-- The Empress is NOT here on purpose: it does not spawn anything, it adds Mult to two cards.
-- Blue Seal's 'blusl' (1364, a Planet from a seal rather than a Joker) is also left out.
local SPAWN_KEY_APPEND = {
    jud = true, sou = true, emp = true, pri = true, fool = true,
    ["8ba"] = true, hal = true, car = true, sixth = true, vag = true, sup = true, sea = true
}
-- Tag rewards that hand over a Joker use the same function with their own key_append
-- (tag.lua: Top-up 'top', Rare 'rta', Uncommon 'uta'). Recording them keeps a skipped blind's
-- node showing what the tag actually gave; the three keys appear nowhere else in the game dump.
local TAG_JOKER_KEY_APPEND = { top = true, rta = true, uta = true }

-- Forwarded through "..." on purpose: vanilla's signature is
-- create_card(_type, area, legendary, _rarity, skip_materialize, soulable, forced_key, key_append)
-- and key_append is the 8th positional argument. Taking it with select() means an extra argument
-- added upstream later cannot shift it.
local original_create_card = create_card
if type(original_create_card) == "function" then
    create_card = function(...)
        local card = original_create_card(...)
        local key_append = select(8, ...)
        if card and key_append then
            if SPAWN_KEY_APPEND[key_append] then
                append_event("gain", card, "spawn")
            elseif TAG_JOKER_KEY_APPEND[key_append] then
                -- Independent row: it comes from a tag, not from the pack / card that happens to
                -- sit right above it on the list.
                append_event("gain", card, "tag")
            end
        end
        return card
    end
end

-- Compact card identity for a hand. card_data() would dump the whole 22-field card_state here --
-- about 1.9 KB per card -- and with 4-7 hands per blind over 39 antes that alone reaches 8.5 MB.
-- The hand view only needs to identify the cards, so keep rank / suit / enhancement / edition /
-- seal and drop the rest.
local function highlighted_cards()
    local cards = {}
    if not G or not G.hand or type(G.hand.highlighted) ~= "table" then return cards end
    for _, card in ipairs(G.hand.highlighted) do
        local base = card.base or {}
        local ability = card.ability or {}
        cards[#cards + 1] = {
            rank = base.value,
            suit = base.suit,
            enhancement = ability.enhancement_key,
            edition = card.edition and card.edition.key,
            seal = card.seal
        }
    end
    return cards
end

-- === per-hand recording ===
-- One entry per hand played or discarded, stored on the blind it happened in (node.hand_plays).
-- The hand type comes from get_poker_hand_info while the cards are still highlighted; the score
-- is backfilled later by the check_and_set_high_score hook. This is a second, finer view than the
-- per-blind hand-type summary in node.hands, which is what the archive used to show on its own.
local function append_hand(kind)
    local current = ensure_current_run()
    if not current then return end

    local hand_key = nil
    if kind == "play" and G and G.FUNCS and type(G.FUNCS.get_poker_hand_info) == "function" then
        local ok, text_key = pcall(function()
            return G.FUNCS.get_poker_hand_info(G.hand.highlighted)
        end)
        if ok and text_key and text_key ~= "NULL" then
            hand_key = text_key
        end
    end

    local nodes = current.nodes
    if type(nodes) ~= "table" or #nodes == 0 then return end
    local node = nodes[#nodes]
    mark_changed(current, #nodes)
    node.hand_plays = node.hand_plays or {}
    local plays = node.hand_plays
    plays[#plays + 1] = {
        kind = kind,
        hand_key = hand_key,
        cards = highlighted_cards(),
        at = now_text()
        -- `chips` is filled in by the check_and_set_high_score hook once this hand finishes.
    }
    -- A blind is normally a handful of hands, but keep a hard ceiling in case a mod hands out
    -- extra hands indefinitely. Dropping the oldest is preferable to a runaway file.
    if #plays > MAX_HAND_PLAYS_PER_BLIND then table.remove(plays, 1) end
    current.updated_at = now_text()
end

local function snapshot_final_state(current)
    if not current or not G or not G.GAME then return end
    mark_changed(current)
    local blind_key, blind_name, blind_fallback = blind_data()

    current.updated_at = now_text()
    current.final_ante = current_ante()
    current.final_round = current_round()
    current.blind_key = blind_key or current.blind_key
    current.blind_name = blind_name or current.blind_name
    current.blind_fallback = blind_fallback or current.blind_fallback
    current.final_money = G.GAME.dollars
    current.hands_left = G.GAME.current_round and G.GAME.current_round.hands_left or nil
    current.discards_left = G.GAME.current_round and G.GAME.current_round.discards_left or nil
    current.win_ante = G.GAME.win_ante
    -- Ante, not G.GAME.won: vanilla sets won the moment you reach the act-8 boss, before it knows
    -- whether you cleared it, so a lost boss would otherwise be filed as an endless run.
    current.endless_reached = (G.GAME.round_resets and G.GAME.win_ante and G.GAME.round_resets.ante > G.GAME.win_ante) or false

    current.final_jokers, current.final_joker_count = area_cards(G.jokers, 40)
    current.final_consumables, current.final_consumable_count = area_cards(G.consumeables, 20)
    current.final_deck, current.final_deck_count = playing_cards(MAX_FINAL_CARDS)

    current.vouchers = {}
    for key, used in pairs(G.GAME.used_vouchers or {}) do
        if used then current.vouchers[#current.vouchers + 1] = { key = key, set = "Voucher" } end
    end

    current.tags = {}
    for _, tag in ipairs(G.GAME.tags or {}) do
        if tag then current.tags[#current.tags + 1] = { key = tag.key, fallback = tag.name } end
    end

    local scores = G.GAME.round_scores or {}
    -- Jokers whose tooltip reads global run state instead of their own ability: Supernova reads
    -- G.GAME.hands[*].played, Fortune Teller reads G.GAME.consumeable_usage_total.tarot. A card
    -- rebuilt from the archive therefore hovers with the CURRENT run's numbers (or zeros). Store
    -- the two globals so the detail page can print them as text instead of trusting the tooltip.
    current.tarot_used_total = (G.GAME.consumeable_usage_total and G.GAME.consumeable_usage_total.tarot) or 0
    for _, card in ipairs(G.jokers and G.jokers.cards or {}) do
        if card and card.ability and card.ability.name == "Fortune Teller" then
            current.fortune_teller_extra = tonumber(card.ability.extra) or 1
        end
    end
    -- Final poker-hand levels (user request, 2026-12-06). Kept out of final_jokers / final_deck so
    -- the final-state tab stays short: a leveled run can have a dozen rows here.
    current.hand_levels = {}
    for key, hand in pairs(G.GAME.hands or {}) do
        if type(hand) == "table" then
            local visible
            if type(hand.visible) == 'boolean' then visible = hand.visible end
            current.hand_levels[#current.hand_levels + 1] = {
                key = hand.key or key,
                level = tonumber(hand.level) or 1,
                chips = tonumber(hand.chips),
                mult = tonumber(hand.mult),
                played = tonumber(hand.played) or 0,
                visible = visible,
                order = tonumber(hand.order) or 99
            }
        end
    end
    table.sort(current.hand_levels, function(a, b)
        if a.level ~= b.level then return a.level > b.level end
        if a.order ~= b.order then return a.order < b.order end
        return tostring(a.key) < tostring(b.key)
    end)
    current.cards_played = scores.cards_played and scores.cards_played.amt or current.cards_played
    current.cards_discarded = scores.cards_discarded and scores.cards_discarded.amt or current.cards_discarded
    current.cards_purchased = scores.cards_purchased and scores.cards_purchased.amt or current.cards_purchased
    current.times_rerolled = scores.times_rerolled and scores.times_rerolled.amt or current.times_rerolled
end

local function finalize_run(result)
    local current = ensure_current_run()
    if not current then return end

    snapshot_final_state(current)

    if result == "win" then
        current.won = true
        if current.result ~= "endless_loss" then
            current.result = "win"
            current.status = "finished"
            current.finished_at = current.finished_at or now_text()
        end
    elseif result == "endless_loss" then
        current.won = true
        current.result = "endless_loss"
        current.status = "finished"
        current.finished_at = now_text()
    elseif result == "loss" then
        current.result = current.won and "endless_loss" or "loss"
        current.status = "finished"
        current.finished_at = now_text()
    end

    G.GAME[CURRENT_KEY] = current
    return upsert_run(current)
end

-- One record per blind node: which poker hands were played in that blind, the chips it took, the
-- money left when it ended. Ante and slot combine into the 1-1 / 1-2 / 1-3 label the detail page
-- groups by. played_this_round is reset at the start of each round, so reading it in end_round
-- gives exactly that blind's hands.
local function blind_slot()
    local blind = G and G.GAME and G.GAME.blind or nil
    local kind = (blind and type(blind.get_type) == "function") and blind:get_type() or nil
    if kind == "Big" then return 2 end
    if kind == "Boss" then return 3 end
    return 1
end

-- The joker row as it stands when a blind opens. Storing presence per blind means a joker's
-- lifetime is read by looking, not by pairing buy and sell events: a joker that is destroyed,
-- transformed, eaten or self-destructs simply stops showing up in the next snapshot, and nothing
-- has to be inferred. Keys only, in row order, so two copies of the same joker stay two entries
-- and a 25-blind run grows by roughly 1 KB. The one thing this cannot see is a joker bought and
-- sold inside the same shop -- it never opens a blind. The buy/sell rows still record that.
local function joker_keys()
    local area = G and G.jokers
    if type(area) ~= "table" or type(area.cards) ~= "table" then return nil end
    local keys = {}
    for _, card in ipairs(area.cards) do
        local center = card and card.config and card.config.center
        local key = center and center.key
        if key then keys[#keys + 1] = key end
    end
    if #keys == 0 then return nil end
    return keys
end

-- A blind owns itself plus the shop that follows it. The node is opened at the START of the blind,
-- right after new_round() has installed G.GAME.blind, so actions taken during the fight -- tarot
-- uses, hands played -- already have a node to land on. Before this change the node was created
-- at end_round, and anything used in combat was filed under the previous blind.
local function begin_blind()
    local current = current_run_record()
    if not current or not G or not G.GAME then return end
    local ante = tonumber(current_ante())
    if not ante then return end
    local slot = blind_slot()
    -- The chosen blind is on round_resets before new_round installs G.GAME.blind; reading the
    -- latter at blind start can still see the previous blind's config, which loses the boss name
    -- (1-3 showed as a bare "1-3" while 1-1 / 1-2 were fine). Prefer the chosen object.
    local chosen = G.GAME.round_resets and G.GAME.round_resets.blind
    local chosen_config = chosen and chosen.config and chosen.config.blind
    local key = chosen_config and chosen_config.key
    local name = chosen_config and chosen_config.name
    local fallback = chosen and chosen.name
    if not key then key, name, fallback = blind_data() end
    current.nodes = current.nodes or {}
    current.nodes[#current.nodes + 1] = {
        ante = ante,
        slot = slot,
        label = tostring(ante) .. "-" .. tostring(slot),
        blind_key = key,
        blind_name = name,
        blind_fallback = fallback,
        chips = 0,
        dollars = 0,
        hands_left = 0,
        discards_left = 0,
        hands = {},
        hand_plays = {},
        shop = { packs = 0, purchased = 0, rerolls = 0, vouchers = {}, items = {} },
        jokers = joker_keys(),
        at = now_text()
    }
    mark_changed(current, #current.nodes)
    -- 进行中的局也保留当前牌组/牌型/优惠券，中途重开时不至于只剩开局快照。
    pcall(snapshot_final_state, current)
    -- Fallback win (user decision, 2026-12-05): reaching act 9 means the act-8 boss was cleared.
    -- win_game() stays the primary signal; this covers the paths where it never runs (a console
    -- jump, a mod that skips the win screen, an odd blind_on_deck at the time end_round fires).
    -- win_saved_id makes it fire once per record, and finalize_run ignores a second call anyway.
    local win_ante = tonumber(G.GAME.win_ante) or 8
    if win_saved_id ~= current.id and ante > win_ante then
        local ok, saved = pcall(finalize_run, "win")
        if ok and saved then
            win_saved_id = current.id
            print("[BalatroRunArchive] win captured (act 9) id=" .. tostring(current.id))
            return
        elseif not ok then
            -- Leave the guard clear: the next blind / win_game() can still try again.
            print("[BalatroRunArchive] act-9 win capture failed: " .. tostring(saved))
        end
    end
    upsert_run(current)
end

-- A skipped blind still owns a node. It carries no score, but it is where the tag and anything the
-- tag hands over (a free pack, a Joker) are filed, so the "by ante" grid keeps a clickable cell
-- instead of a blank one. Must run BEFORE the vanilla skip_blind: that function flips
-- blind_on_deck to the next blind and fires the tag on the same frame.
local SKIP_BLIND_SLOT = { Small = 1, Big = 2, Boss = 3 }

local function begin_skipped_blind(tag)
    local current = current_run_record()
    if not current or not G or not G.GAME then return end
    local resets = G.GAME.round_resets or {}
    local ante = tonumber(resets.ante) or tonumber(current_ante())
    if not ante then return end
    local on_deck = G.GAME.blind_on_deck
    local slot = SKIP_BLIND_SLOT[on_deck]
    if not slot then return end

    local label = tostring(ante) .. "-" .. tostring(slot)
    current.nodes = current.nodes or {}
    local nodes = current.nodes
    -- Skip-SL can rewind past this point and fire the hook again; never open the same cell twice.
    for _, node in ipairs(nodes) do
        if node.label == label and node.skipped then return end
    end

    local chosen = resets.blind_choices and resets.blind_choices[on_deck]
    local chosen_config = chosen and chosen.config and chosen.config.blind
    -- Only the small and big blind can be skipped. Their keys are fixed, so name them directly
    -- instead of leaving "?" when blind_choices does not carry the config on this path.
    local blind_key = (slot == 1 and "bl_small") or (slot == 2 and "bl_big") or nil
    local blind_name = (slot == 1 and "Small Blind") or (slot == 2 and "Big Blind") or nil
    nodes[#nodes + 1] = {
        ante = ante,
        slot = slot,
        label = label,
        blind_key = (chosen_config and chosen_config.key) or blind_key,
        blind_name = (chosen_config and chosen_config.name) or blind_name,
        blind_fallback = (chosen and chosen.name) or blind_name,
        skipped = true,
        tag = tag and { key = tag.key, fallback = tag.name } or nil,
        chips = 0,
        dollars = 0,
        hands_left = 0,
        discards_left = 0,
        hands = {},
        hand_plays = {},
        shop = { packs = 0, purchased = 0, rerolls = 0, vouchers = {}, items = {} },
        jokers = joker_keys(),
        at = now_text()
    }
    mark_changed(current, #nodes)
    pcall(snapshot_final_state, current)
    current.updated_at = now_text()
    upsert_run(current)
end

-- Fills in the numbers that only exist once the round is over. end_round defers its own work into
-- a delayed event, and played_this_round is zeroed at the start of the next round, so this runs at
-- the call site. The node itself was already opened by begin_blind().
local function capture_node()
    local current = current_run_record()
    if not current or not G or not G.GAME then return end
    local nodes = current.nodes
    if type(nodes) ~= "table" or #nodes == 0 then
        -- A restored run may arrive here without a fresh node (older save).
        begin_blind()
        nodes = current.nodes
        if type(nodes) ~= "table" or #nodes == 0 then return end
    end
    local node = nodes[#nodes]

    local hands = {}
    for hand_key, state in pairs(G.GAME.hands or {}) do
        local played = tonumber(state.played_this_round) or 0
        if played > 0 then hands[#hands + 1] = { key = hand_key, count = played } end
    end
    table.sort(hands, function(a, b)
        if a.count ~= b.count then return a.count > b.count end
        return tostring(a.key) < tostring(b.key)
    end)

    local round_state = G.GAME.current_round or {}
    mark_changed(current, #nodes)
    -- If the blind was still unnamed at blind start, fill it in now that the round is complete.
    if not node.blind_name or node.blind_name == "" then
        local key, name, fallback = blind_data()
        if key then node.blind_key = key end
        if name then node.blind_name = name end
        if fallback then node.blind_fallback = fallback end
    end
    node.chips = tonumber(G.GAME.chips) or 0
    node.dollars = tonumber(G.GAME.dollars) or 0
    node.hands_left = tonumber(round_state.hands_left) or 0
    node.discards_left = tonumber(round_state.discards_left) or 0
    node.hands = hands
    upsert_run(current)
end

-- The shop totals between two blinds: packs opened, cards bought, rerolls spent, vouchers claimed.
-- The items themselves are already on the node (append_event puts them there as they happen), so
-- this only fills in the four counters. new_round() clears current_round.used_packs, so it has to
-- run before that, and the counters are diffs because round_scores accumulate across the run.
local function capture_shop()
    local current = current_run_record()
    if not current or not G or not G.GAME then return end
    local nodes = current.nodes
    if type(nodes) ~= "table" or #nodes == 0 then return end
    local node = nodes[#nodes]
    local shop = node.shop
    if type(shop) == "table" and shop.finalized then return end
    mark_changed(current, #nodes)
    if type(shop) ~= "table" then
        shop = {}
        node.shop = shop
    end
    shop.items = shop.items or {}

    local packs = 0
    local round_state = G.GAME.current_round or {}
    for _, state in pairs(round_state.used_packs or {}) do
        if state == "USED" then packs = packs + 1 end
    end

    local scores = G.GAME.round_scores or {}
    local rerolls = tonumber(scores.times_rerolled and scores.times_rerolled.amt) or 0
    local purchased = tonumber(scores.cards_purchased and scores.cards_purchased.amt) or 0
    local prev_rerolls = tonumber(current.last_rerolls) or rerolls
    local prev_purchased = tonumber(current.last_purchased) or purchased

    local vouchers = {}
    for key in pairs(G.GAME.used_vouchers or {}) do vouchers[#vouchers + 1] = key end
    table.sort(vouchers)
    local known = current.last_vouchers or {}
    local fresh = {}
    for _, key in ipairs(vouchers) do
        if not known[key] then fresh[#fresh + 1] = key end
    end

    -- What the player actually bought or used between this blind and the next is already sitting
    -- in shop.items -- append_event wrote it there. Only the counters are computed here.
    shop.packs = packs
    shop.purchased = math.max(0, purchased - prev_purchased)
    shop.rerolls = math.max(0, rerolls - prev_rerolls)
    shop.vouchers = fresh
    shop.finalized = true
    current.last_rerolls = rerolls
    current.last_purchased = purchased
    current.last_vouchers = {}
    for _, key in ipairs(vouchers) do current.last_vouchers[key] = true end
    upsert_run(current)
end

local function offers(area)
    local result = {}
    for _, card in ipairs(area and area.cards or {}) do
        local center = card.config and card.config.center
        result[#result + 1] = {
            key = center and center.key,
            front = card.config and card.config.card_key,
            set = card.ability and card.ability.set,
            edition = edition_key(card),
            price = card.cost,
            seal = card.seal,
        }
    end
    return result
end

local function current_shop()
    local run = current_run_record()
    local node = run and run.nodes and run.nodes[#run.nodes]
    return node and node.shop, run
end

local observed_pack_area, pack_key, pack_price
local function capture_pack_offers()
    local area = G.pack_cards
    if not in_pack_state() or not area or area == observed_pack_area or #(area.cards or {}) == 0 then return end
    local shop, current = current_shop()
    if not shop then return end
    mark_changed(current, #current.nodes)
    observed_pack_area = area
    shop.pack_offers = shop.pack_offers or {}
    shop.pack_offers[#shop.pack_offers + 1] = {key = pack_key, price = pack_price, cards = offers(area)}
    pack_key, pack_price = nil, nil
end

local function capture_shop_offers()
    if G.STATE ~= G.STATES.SHOP or not G.shop_jokers or not G.shop_booster or not G.shop_vouchers then return end
    local shop, current = current_shop()
    if not shop then return end
    local cards, vouchers, boosters = G.shop_jokers.cards, G.shop_vouchers.cards, G.shop_booster.cards
    if #cards + #vouchers + #boosters == 0 then return end
    local rerolls = G.GAME.round_scores.times_rerolled.amt
    local previous = shop.offers and shop.offers[#shop.offers]
    if previous and previous.roll == rerolls then return end
    mark_changed(current, #current.nodes)
    shop.offers = shop.offers or {}
    shop.offers[#shop.offers + 1] = {
        roll = rerolls, cards = offers(G.shop_jokers),
        vouchers = not previous and offers(G.shop_vouchers) or nil,
        boosters = not previous and offers(G.shop_booster) or nil,
    }
end

local function capture_offers()
    capture_shop_offers()
    capture_pack_offers()
end

local function observe_offers()
    local ok, err = pcall(capture_offers)
    if not ok and err ~= recorder.offer_error then
        recorder.offer_error = err
        print("[ArchiveRecorder] Offer capture failed: " .. tostring(err))
    end
end

local original_open = Card.open
function Card:open(...)
    if self.ability and self.ability.set == "Booster" then
        local center = self.config and self.config.center
        pack_key, pack_price = center and center.key, self.cost
        observed_pack_area = nil
    end
    return original_open(self, ...)
end

local original_update = Game.update
function Game:update(...)
    local result = original_update(self, ...)
    if G.STAGE == G.STAGES.RUN then
        observe_offers()
    end
    return result
end

local original_save_run = save_run
local function encode_checkpoint(current, state)
    if state.checkpoint then return state.checkpoint end
    local nodes = current.nodes
    local parts = state.nodes
    local count = nodes and #nodes or 0
    for n = state.checkpoint_from, count do
        parts[n] = codec.encode_value(nodes[n], RECORD_DEPTH, 2)
    end
    for n = #parts, count + 1, -1 do parts[n] = nil end
    local encoded = codec.encode_record(current, nodes and parts, RECORD_DEPTH)
    local checkpoint = love.data.encode("string", "base64", love.data.compress("string", "zlib", encoded, 1))
    state.checkpoint, state.checkpoint_from = checkpoint, math.huge
    return checkpoint
end

function save_run(...)
    local current = current_run_record()
    if not current or in_pack_state() then return original_save_run(...) end
    observe_offers()
    local state = state_for(current)
    if state.dirty then upsert_run(current) end
    if G.F_NO_SAVING == true then return original_save_run(...) end
    local game = G.GAME
    local encoded_ok, checkpoint = pcall(encode_checkpoint, current, state)
    if not encoded_ok then
        print("[ArchiveRecorder] Checkpoint compression failed: " .. tostring(checkpoint))
        -- Keep a small fallback pointer to the last committed archive record.
        checkpoint = "archive:" .. current.id
    end
    game[CURRENT_KEY] = checkpoint
    local ok, result = pcall(original_save_run, ...)
    game[CURRENT_KEY] = current
    if not ok then error(result, 0) end
    return result
end

local original_game_start_run = Game and Game.start_run
if original_game_start_run then
    function Game:start_run(args)
        -- 新开一局前先给上一局拍最后一张状态快照。原版 start_run 会替换 G.GAME，
        -- 等它返回后再标记 abandoned 时，牌组、牌型等级和优惠券已经取不到了。
        if not (args and args.savetext) then
            local outgoing = current_run_record()
            if outgoing and outgoing.status == "in_progress" then
                local ok, err = pcall(function()
                    snapshot_final_state(outgoing)
                    outgoing.updated_at = now_text()
                    upsert_run(outgoing)
                end)
                if not ok then print("[ArchiveRecorder] abandon snapshot failed: " .. tostring(err)) end
            end
        end
        local result = original_game_start_run(self, args)
        if G and G.GAME then
            -- Any run start clears the win guard. "Continue" (savetext) reuses the loaded record
            -- and does not go through create_new_run_record, which used to leave the guard set.
            win_saved_id = nil
            run_state = nil
            observed_pack_area, pack_key, pack_price = nil, nil, nil
            local raw = args and args.savetext and G.GAME[CURRENT_KEY]
            local archive_id = type(raw) == "string" and raw:match("^archive:(%d+)$")
            local checkpoint = archive_id and storage.load(archive_id) or decode_checkpoint(raw)
            if checkpoint and tonumber(checkpoint.id)
                and tonumber(checkpoint.id) > (storage.index().cleared_through or 0) then
                G.GAME[CURRENT_KEY] = checkpoint
                upsert_run(checkpoint)
            elseif not args or not args.savetext then
                local created = create_new_run_record()
                if created then
                    -- 开局也要写入初始牌组、牌型等级和自带优惠券，之后中途重开也能显示。
                    local ok, err = pcall(function()
                        snapshot_final_state(created)
                        created.updated_at = now_text()
                        upsert_run(created)
                    end)
                    if not ok then print("[ArchiveRecorder] initial snapshot failed: " .. tostring(err)) end
                end
            else
                G.GAME[CURRENT_KEY] = nil
                create_new_run_record()
            end
        end
        return result
    end
end

local original_buy_from_shop = G.FUNCS.buy_from_shop
G.FUNCS.buy_from_shop = function(e)
    observe_offers()
    local card = e and e.config and e.config.ref_table or nil
    local id = e and e.config and e.config.id or nil
    local result = original_buy_from_shop(e)
    if result ~= false and card then
        append_event("buy", card, id)
    end
    return result
end

local original_sell_card = G.FUNCS.sell_card
G.FUNCS.sell_card = function(e)
    local card = e and e.config and e.config.ref_table or nil
    if card then append_event("sell", card) end
    return original_sell_card(e)
end

local original_use_card = G.FUNCS.use_card
G.FUNCS.use_card = function(e, mute, nosave)
    observe_offers()
    local card = e and e.config and e.config.ref_table or nil
    if card and card.ability then
        if card.ability.set == "Voucher" then
            append_event("redeem", card)
        elseif in_pack_state() then
            -- Two buttons inside a pack both route through use_card: "select" takes the card,
            -- "use" spends it right there (only the second carries func = can_use_consumeable).
            -- The direct use is recorded as two rows so it still shows where the card came from:
            -- "Pack -> got Emperor", then "Use Emperor -> got ...". The use row inherits the
            -- pack's phase from append_event.
            if e and e.config and e.config.func == "can_use_consumeable" then
                append_event("gain", card, "pack")
                append_event("use", card)
            else
                append_event("gain", card, "pack") -- taken out of an opened pack
            end
        elseif card.ability.consumeable or card.ability.set == "Booster" then
            append_event("use", card)
        end
    end
    return original_use_card(e, mute, nosave)
end

local original_skip_booster = G.FUNCS.skip_booster
if type(original_skip_booster) == "function" then
    G.FUNCS.skip_booster = function(e)
        observe_offers()
        append_event("skip", nil, "booster")
        return original_skip_booster(e)
    end
end

-- Skipping a blind: the node has to exist before the original runs, because vanilla reads
-- blind_on_deck and then fires the tag on the same frame. The tag lives on the button's
-- tag_container child (vanilla reads it the same way), not on e.config.
local original_skip_blind = G.FUNCS.skip_blind
if type(original_skip_blind) == "function" then
    G.FUNCS.skip_blind = function(e)
        local tag = e and e.config and e.config.ref_table or nil
        local ok, container = pcall(function()
            return e and e.UIBox and e.UIBox:get_UIE_by_ID("tag_container")
        end)
        if ok and container and container.config and container.config.ref_table then
            tag = container.config.ref_table
        end
        local ok2, err2 = pcall(begin_skipped_blind, tag)
        if not ok2 then print("[BalatroRunArchive] skip blind failed: " .. tostring(err2)) end
        return original_skip_blind(e)
    end
end

local original_check_and_set_high_score = check_and_set_high_score
function check_and_set_high_score(score, amt)
    if score == "hand" then
        local current = current_run_record()
        if current then
            local n = tonumber(amt)
            if n then
                current.best_hand_score = math.max(tonumber(current.best_hand_score) or 0, n)
            end
            current.updated_at = now_text()
            mark_changed(current)
            -- Same call also carries the score of THIS hand (state_events.lua:1033 passes
            -- hand_chips*mult). Scoring is blocking, so the last play without a score on the
            -- current blind is the one that just finished. Discards never get one.
            if n then
                local nodes = current.nodes
                if type(nodes) == "table" and #nodes > 0 then
                    local plays = nodes[#nodes].hand_plays
                    if type(plays) == "table" then
                        for i = #plays, 1, -1 do
                            if plays[i].kind == "play" and plays[i].chips == nil then
                                plays[i].chips = math.floor(n)
                                mark_changed(current, #nodes)
                                break
                            end
                        end
                    end
                end
            end
        end
    end
    return original_check_and_set_high_score(score, amt)
end

-- The win is recorded when vanilla's own win_game() runs, not when G.GAME.won turns true.
-- end_round() sets won as soon as `ante >= win_ante and blind_on_deck == 'Boss'` -- before it
-- checks whether the boss was actually cleared -- so losing the act-8 boss leaves the flag true
-- and an earlier version of this file filed that as a win. win_game() is only reached from the
-- branch where the boss died (game_over == false), so it is the event worth trusting.
local function mark_win()
    local current = current_run_record()
    if not current or not current.id then return end
    if win_saved_id == current.id then return end
    -- Only claim the id after finalize succeeds. Setting it first used to turn a failed write into
    -- a permanent miss: the second net (create_UIBox_win) and the act-9 fallback would then see the
    -- id as already handled and skip their retry.
    local ok, saved = pcall(finalize_run, "win")
    if ok and saved then
        win_saved_id = current.id
        print("[BalatroRunArchive] win captured id=" .. tostring(current.id))
    elseif not ok then
        print("[BalatroRunArchive] win capture failed: " .. tostring(saved))
    end
end

local original_win_game = win_game
if type(original_win_game) == "function" then
    win_game = function(...)
        mark_win()
        return original_win_game(...)
    end
end

-- Kept as a second net: the win screen is built right after win_game(), and some mods rebuild it
-- on its own. mark_win() is idempotent, so calling it twice costs nothing.
local original_create_UIBox_win = create_UIBox_win
function create_UIBox_win(...)
    mark_win()
    return original_create_UIBox_win(...)
end

local original_update_game_over = Game and Game.update_game_over
if original_update_game_over then
    function Game:update_game_over(dt)
        if G and G.GAME and not G.STATE_COMPLETE then
            local result = (G.GAME.round_resets and G.GAME.win_ante and G.GAME.round_resets.ante > G.GAME.win_ante) and "endless_loss" or "loss"
            finalize_run(result)
        end
        return original_update_game_over(self, dt)
    end
end

-- Capture the node before the round actually ends: end_round defers its own work into a delayed
-- event of its own, and played_this_round is zeroed when the next round starts.
local original_end_round = rawget(_G, "end_round")
if type(original_end_round) == "function" then
    _G.end_round = function(...)
        local ok, err = pcall(capture_node)
        if not ok then print("[BalatroRunArchive] node capture failed: " .. tostring(err)) end
        return original_end_round(...)
    end
end

-- The shop sits between two blinds and new_round clears current_round at the end of it, so the
-- shop numbers have to be read before that reset happens. The new node is opened AFTER the
-- original new_round, because that is when G.GAME.blind becomes the upcoming blind -- doing it
-- before would stamp the previous blind's name onto the new node.
local original_new_round = rawget(_G, "new_round")
if type(original_new_round) == "function" then
    _G.new_round = function(...)
        local ok, err = pcall(capture_shop)
        if not ok then print("[BalatroRunArchive] shop capture failed: " .. tostring(err)) end
        local result = original_new_round(...)
        local ok2, err2 = pcall(begin_blind)
        if not ok2 then print("[BalatroRunArchive] blind start failed: " .. tostring(err2)) end
        return result
    end
end

-- === per-hand recording ===
-- Two hooks collect the finer view: the hand type and cards are sampled BEFORE the original
-- handlers consume G.hand.highlighted, and the score is backfilled by check_and_set_high_score
-- when the game finishes scoring. Vanilla calls that function once per hand with the final
-- hand_chips*mult (state_events.lua:1033), so no delayed diffing is needed.
local original_play_cards = G.FUNCS.play_cards_from_highlighted
if type(original_play_cards) == "function" then
    G.FUNCS.play_cards_from_highlighted = function(e)
        local ok, err = pcall(append_hand, "play")
        if not ok then print("[BalatroRunArchive] hand capture failed: " .. tostring(err)) end
        return original_play_cards(e)
    end
end

local original_discard_cards = G.FUNCS.discard_cards_from_highlighted
if type(original_discard_cards) == "function" then
    -- Vanilla signature is (e, hook). The second flag is set by The Hook's forced discard
    -- (blind.lua press_play -> discard_cards_from_highlighted(nil, true)); with it, vanilla skips
    -- "ease_discard(-1)" and "G.STATE = DRAW_TO_HAND". Dropping it makes the forced discard spend
    -- a player discard and jump the state machine mid-play, which is what left the boss stuck.
    G.FUNCS.discard_cards_from_highlighted = function(e, hook)
        local ok, err = pcall(append_hand, "discard")
        if not ok then print("[BalatroRunArchive] discard capture failed: " .. tostring(err)) end
        return original_discard_cards(e, hook)
    end
end

-- An offer is separate from a transaction. Preserve each category's existing count rule.
local function purchase_set(item)
    local set = item.set
    if set == "Voucher" then
        if item.kind == "redeem" then return set end
    elseif set == "Tarot" or set == "Planet" or set == "Booster" then
        if item.kind == "use" then return set end
    elseif item.kind == "buy" then
        return set or "Other"
    end
end

local function build_purchase_stats(all_runs)
    local data = {}
    for _, run in ipairs(all_runs) do
        local full = storage.report(run.id)
        for _, node in ipairs(full and full.nodes or {}) do
            local items = node.items or {}
            local function add(set, key, name)
                local bucket = data[set]
                if not bucket then
                    bucket = { total = 0, items = {}, order = {} }
                    data[set] = bucket
                end
                local item_key = key or name or "?"
                local entry = bucket.items[item_key]
                if not entry then
                    entry = { key = key, name = name, count = 0 }
                    bucket.items[item_key] = entry
                    bucket.order[#bucket.order + 1] = item_key
                end
                entry.count = entry.count + 1
                bucket.total = bucket.total + 1
            end
            for _, item in ipairs(items) do
                local set = purchase_set(item)
                if set then add(set, item.key, item.name) end
            end
        end
    end
    for _, bucket in pairs(data) do
        table.sort(bucket.order, function(a, b)
            local ca, cb = bucket.items[a].count, bucket.items[b].count
            if ca ~= cb then return ca > cb end
            return tostring(a) < tostring(b)
        end)
    end
    return data
end

local function purchase_cache(all_runs)
    local key = storage.revision
    local cache = purchase_stats_cache
    if not cache or cache.key ~= key then
        cache = { key = key, data = build_purchase_stats(all_runs) }
        purchase_stats_cache = cache
    end
    return cache.data
end

recorder.api = {
    version = 2,

    report = storage.report,
    blind = storage.blind,
    purchase_set = purchase_set,
    revision = function()
        storage.index()
        return storage.revision
    end,
    clear = function()
        storage.clear()
        if G and G.GAME then G.GAME[CURRENT_KEY] = nil end
        run_state = nil
    end,

    profile = function()
        return G and G.SETTINGS and G.SETTINGS.profile or 1
    end,

    runs = function()
        local a = storage.index()
        return a and a.runs or {}
    end,

    load = function(id)
        return storage.load(id)
    end,

    -- { ["Joker"] = { total = n, items = { [key] = { key, name, count } }, order = { key, ... } }, ... }
    purchases = function()
        local a = storage.index()
        return purchase_cache(a and a.runs or {})
    end,

    -- Where a single purchase key showed up: one entry per run that bought it, with the blind.
    purchase_nodes = function(key, set)
        local out = {}
        if not key then return out end
        local a = storage.index()
        for _, summary in ipairs(a and a.runs or {}) do
            local full = storage.report(summary.id)
            local hits = {}
            for _, node in ipairs(full and full.nodes or {}) do
                local count = 0
                for _, item in ipairs(node.items or {}) do
                    local category = purchase_set(item)
                    if item.key == key and category and (not set or category == set) then
                        count = count + 1
                    end
                end
                if count > 0 then
                    hits[#hits + 1] = {
                        ordinal = node.ordinal, label = node.label, ante = node.ante,
                        slot = node.slot, count = count,
                    }
                end
            end
            if #hits > 0 then
                out[#out + 1] = { id = full.id, seed = full.seed, deck_key = full.deck_key, hits = hits }
            end
        end
        return out
    end,
}

_G.BalatroArchiveRecorder = recorder
-- Comfort Pack checks this global before loading its own run-history writer.
local legacy_api = setmetatable({version = 1}, {__index = recorder.api})
local legacy_archive = rawget(_G, "BalatroRunArchive") or {}
legacy_archive.api = legacy_api
_G.BalatroRunArchive = legacy_archive
return recorder
