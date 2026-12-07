-- ==========================================================
-- Configuration
-- ==========================================================
local TTS_LANG = 'fr'

-- Anti-abus & garde-fous (serveur)
local COOLDOWN_MS = 2500           -- doit matcher côté client, mais c'est le serveur qui tranche
local MAX_TEXT_LEN = 200           -- Limite de l'API Google TTS (client=tw-ob)
local MIN_RADIUS = 1.5
local MAX_RADIUS = 25.0            -- borne "raisonnable" (évite un broadcast serveur-wide)

-- Cache simple pour éviter des requêtes HTTP répétées sur les mêmes phrases
local CACHE_TTL_MS = 15 * 60 * 1000
local ttsCache = {}                -- [cacheKey] = { ts = GetGameTimer(), audioBase64 = "..." }

-- Cooldown serveur (anti-spam réel)
local lastSendAt = {}              -- [src] = GetGameTimer()
local lastSystemAt = {}            -- [src] = GetGameTimer() (export SpeakFor)

local WhitelistedDiscords = {
    ['173099931614052352'] = true, -- Shleidja
    ['205165653257093120'] = true, -- Qidou
    ['258347959131832320'] = true, -- NekoLuna
    ['695228033694564362'] = true -- Mirae
}

local function isPlayerAuthorized(source)
    local identifiers = GetPlayerIdentifiers(source)
    for _, id in ipairs(identifiers) do
        if string.match(id, '^discord:') then
            local discordId = string.gsub(id, 'discord:', '')
            if WhitelistedDiscords[discordId] then
                return true
            end
        end
    end
    return false
end

-- ==========================================================
-- Utilitaires Base64 (Lua Pur)
-- ==========================================================
local b64chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'

local function encodeBase64(data)
    return ((data:gsub('.', function(x)
        local r, byte = '', x:byte()
        for i = 8, 1, -1 do
            r = r .. (byte % 2 ^ i - byte % 2 ^ (i - 1) > 0 and '1' or '0')
        end
        return r
    end) .. '0000'):gsub('%d%d%d?%d?%d?%d?', function(x)
        if (#x < 6) then return '' end
        local c = 0
        for i = 1, 6 do
            c = c + (x:sub(i, i) == '1' and 2 ^ (6 - i) or 0)
        end
        return b64chars:sub(c + 1, c + 1)
    end) .. ({ '', '==', '=' })[#data % 3 + 1])
end

-- ==========================================================
-- Utilitaires (validation & sécurité)
-- ==========================================================
local function trim(s)
    return (s:gsub('^%s+', ''):gsub('%s+$', ''))
end

local function sanitizeText(text)
    if type(text) ~= 'string' then return nil end
    -- Pas de multi-lignes / contrôles
    text = text:gsub('[\r\n\t]', ' ')
    text = trim(text)
    if text == '' then return nil end
    if #text > MAX_TEXT_LEN then
        text = text:sub(1, MAX_TEXT_LEN)
    end
    return text
end

local function clampRadius(r)
    r = tonumber(r) or 7.0
    if r < MIN_RADIUS then r = MIN_RADIUS end
    if r > MAX_RADIUS then r = MAX_RADIUS end
    return r
end

local function isOnCooldown(src)
    local now = GetGameTimer()
    local last = lastSendAt[src] or 0
    if now - last < COOLDOWN_MS then
        return true
    end
    lastSendAt[src] = now
    return false
end

AddEventHandler('playerDropped', function()
    local src = source
    lastSendAt[src] = nil
    lastSystemAt[src] = nil
end)

-- ==========================================================
-- Diffusion (factorisée : /tts joueur + export serveur SpeakFor)
-- ==========================================================

-- @desc Envoie l'audio à l'émetteur puis aux joueurs dans le rayon
local function broadcastAudio(src, senderName, senderCoords, radius, audioBase64, noEmote)
    TriggerClientEvent('shl_tts:playAudio', src, audioBase64, 1.0, senderName, src, noEmote)

    for _, playerId in ipairs(GetPlayers()) do
        local targetId = tonumber(playerId)
        if targetId and targetId ~= src then
            local targetPed = GetPlayerPed(targetId)
            if targetPed and DoesEntityExist(targetPed) then
                local targetCoords = GetEntityCoords(targetPed)
                local distance = #(senderCoords - targetCoords)

                if distance <= radius then
                    -- Atténuation du volume en fonction de la distance
                    local volume = math.max(0.05, 1.0 - (distance / radius))
                    TriggerClientEvent('shl_tts:playAudio', targetId, audioBase64, volume, senderName, src, noEmote)
                end
            end
        end
    end
end

-- @desc Fait prononcer un texte par un joueur. Ne vérifie NI la whitelist NI le
-- cooldown : les appelants s'en chargent selon leur contexte.
-- @param noEmote true pour ne pas déclencher l'emote « carnet » chez l'émetteur
local function speak(src, text, voiceRange, noEmote)
    local senderName = GetPlayerName(src)
    local cleanedText = sanitizeText(text)
    if not cleanedText then return end

    -- Ne pas faire confiance aux coords/range client
    local senderPed = GetPlayerPed(src)
    if not senderPed or senderPed == 0 or not DoesEntityExist(senderPed) then return end
    local senderCoords = GetEntityCoords(senderPed)
    local radius = clampRadius(voiceRange)

    -- Construction de l'URL Google TTS
    local encodedText = cleanedText:gsub("([^%w ])", function(c)
        return string.format("%%%02X", string.byte(c))
    end):gsub(" ", "%%20")

    local url = ('https://translate.google.com/translate_tts?ie=UTF-8&tl=%s&client=tw-ob&q=%s&textlen=%s'):format(TTS_LANG, encodedText, #cleanedText)

    local cacheKey = ('%s|%s'):format(TTS_LANG, encodedText)
    local now = GetGameTimer()
    local cached = ttsCache[cacheKey]
    if cached and (now - cached.ts) <= CACHE_TTL_MS and cached.audioBase64 and cached.audioBase64 ~= '' then
        broadcastAudio(src, senderName, senderCoords, radius, cached.audioBase64, noEmote)
        return
    end

    -- Requête HTTP côté serveur pour récupérer l'audio (évite les problèmes CORS côté client)
    PerformHttpRequest(url, function(statusCode, responseData, headers)
        if statusCode ~= 200 or not responseData or #responseData == 0 then
            print(('[shl_tts] Erreur TTS: HTTP %s'):format(tostring(statusCode)))
            return
        end

        local audioBase64 = encodeBase64(responseData)
        ttsCache[cacheKey] = { ts = GetGameTimer(), audioBase64 = audioBase64 }

        broadcastAudio(src, senderName, senderCoords, radius, audioBase64, noEmote)
    end, 'GET', '', {
        ['User-Agent'] = 'Mozilla/5.0',
        ['Referer'] = 'https://translate.google.com/'
    })
end

-- ==========================================================
-- Événements Réseau
-- ==========================================================
RegisterNetEvent('shl_tts:send', function(text, x, y, z, voiceRange)
    local src = source
    if not isPlayerAuthorized(src) then return end
    if isOnCooldown(src) then return end

    speak(src, text, voiceRange, false)
end)

-- @desc Export SERVEUR uniquement : fait prononcer un texte par un joueur sans
-- passer par la whitelist du /tts. Inaccessible aux clients.
-- Usage : exports['shl-tts']:SpeakFor(src, "Ministère", 15.0, true)
exports('SpeakFor', function(src, text, radius, noEmote)
    src = tonumber(src)
    if not src or src <= 0 then return false end
    if type(text) ~= 'string' then return false end

    local now = GetGameTimer()
    if lastSystemAt[src] and (now - lastSystemAt[src]) < COOLDOWN_MS then return false end
    lastSystemAt[src] = now

    speak(src, text, radius, noEmote ~= false)
    return true
end)

RegisterNetEvent('shl_tts:requestAuth', function()
    local src = source
    TriggerClientEvent('shl_tts:authResult', src, isPlayerAuthorized(src))
end)

RegisterNetEvent('shl_tts:requestOpen', function()
    local src = source
    if isPlayerAuthorized(src) then
        TriggerClientEvent('shl_tts:openPanel', src, MAX_TEXT_LEN)
    else
        TriggerClientEvent('chat:addMessage', src, { color = {255, 100, 100}, args = {'TTS', 'Vous n\'avez pas la permission d\'ouvrir le menu TTS.'} })
    end
end)

RegisterNetEvent('shl_tts:stop', function(x, y, z, voiceRange)
    local src = source
    if not isPlayerAuthorized(src) then return end

    -- Ne pas faire confiance aux coords/range client
    local senderPed = GetPlayerPed(src)
    if not senderPed or senderPed == 0 or not DoesEntityExist(senderPed) then return end
    local senderCoords = GetEntityCoords(senderPed)
    local radius = clampRadius(voiceRange)

    for _, playerId in ipairs(GetPlayers()) do
        local targetId = tonumber(playerId)
        if targetId and targetId ~= src then
            local targetPed = GetPlayerPed(targetId)
            if targetPed and DoesEntityExist(targetPed) then
                local targetCoords = GetEntityCoords(targetPed)
                local distance = #(senderCoords - targetCoords)

                if distance <= radius then
                    TriggerClientEvent('shl_tts:stopAudio', targetId)
                end
            end
        end
    end
end)

-- ==========================================================
-- Commandes serveur (compat chat)
-- ==========================================================
RegisterCommand('tts', function(src, args)
    if src == 0 then return end
    if not isPlayerAuthorized(src) then return end
    if not args or #args == 0 then
        TriggerClientEvent('shl_tts:clientTogglePanel', src)
        return
    end
    TriggerClientEvent('shl_tts:clientSendText', src, table.concat(args, ' '))
end, false)

RegisterCommand('ttsc', function(src)
    if src == 0 then return end
    if not isPlayerAuthorized(src) then return end
    TriggerClientEvent('shl_tts:clientCloseOrStop', src)
end, false)

-- Alias au cas où /tts serait capturé par un autre système
RegisterCommand('shltts', function(src, args)
    if src == 0 then return end
    if not isPlayerAuthorized(src) then return end
    if not args or #args == 0 then
        TriggerClientEvent('shl_tts:clientTogglePanel', src)
        return
    end
    TriggerClientEvent('shl_tts:clientSendText', src, table.concat(args, ' '))
end, false)

RegisterCommand('shlttsc', function(src)
    if src == 0 then return end
    if not isPlayerAuthorized(src) then return end
    TriggerClientEvent('shl_tts:clientCloseOrStop', src)
end, false)
