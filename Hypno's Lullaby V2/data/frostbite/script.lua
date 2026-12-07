-- ===== Psych Online replay support (Lullaby) ===============================================================================
-- Replays only store the note keys (+ shift/ctrl/alt/space). While recording, this script adds its own entries to the
-- replay's input list: [songPosition, "LR:<KIND>:<payload>", 0]. The replay player skips ids it doesn't know, and on
-- playback this script reads them back, so a replay shows what was really recorded instead of re-rolling the mechanic.
-- If a leaderboard upload ever gets rejected because of those entries, set LR_RECORD to false.
local LR_RECORD = true
local lrOnline = type(_G.playsAsBF) == 'function'      -- Psych Online only
local lrReplaying = false
local lrHasData = false                                 -- the replay was recorded with this script (has its INIT marker)
local lrEvents = {}                                     -- { {t = ms, kind = 'XX_KEY', payload = '...'}, ... } in recorded order

local function lrRecord(t, kind, payload)
    if not (LR_RECORD and lrOnline) or lrReplaying then return end
    setVar('lrPayload', 'LR:' .. kind .. ':' .. tostring(payload))
    runHaxeCode('if (game.replayRecorder != null) game.replayRecorder.data.inputs.push([' ..
        string.format('%.3f', t) .. ', game.variables.get("lrPayload"), 0]);')
end

-- the ReplayPlayer is created after onCreate but before onCreatePost, so call this from onCreatePost
local lrReady, lrStarted = false, false
local function lrLoad(initKind)
    if not lrOnline then return end
    lrEvents = {}
    lrHasData = false
    -- runHaxeCode's return value isn't reliable across builds, so the results go through game.variables (getVar)
    setVar('lrIsReplay', false)
    setVar('lrRows', '')
    setVar('lrReady', false)
    runHaxeCode([[
        var rows = [];
        if (game.replayPlayer != null) {
            game.variables.set('lrIsReplay', true);
            for (e in game.replayPlayer.data.inputs) {
                var id:String = Std.string(e[1]);
                if (StringTools.startsWith(id, 'LR:')) rows.push(Std.string(e[0]) + '|' + id);
            }
        }
        game.variables.set('lrReady', game.replayPlayer != null || game.replayRecorder != null);
        game.variables.set('lrRows', rows.join('\n'));
    ]])
    lrReplaying = getVar('lrIsReplay') == true
    lrReady = getVar('lrReady') == true
    if not lrReplaying then return end
    local s = getVar('lrRows')
    for row in string.gmatch(type(s) == 'string' and s or '', '[^\n]+') do
        local t, kind, payload = string.match(row, '^([^|]+)|LR:([%w_]+):(.*)$')
        if t then
            if kind == initKind then
                lrHasData = true
                lrEvents.init = payload
            else
                table.insert(lrEvents, { t = tonumber(t), kind = kind, payload = payload })
            end
        end
    end
    debugPrint('[Lullaby replay] ' .. initKind .. ': ' .. #lrEvents .. ' recorded mechanic events found')
end
-- ============================================================================================================================

-- Loads the recording (replay) or writes the INIT marker (recording). Safe to call from onCreate AND onCreatePost: scripts added
-- mid-song with addLuaScript never get onCreatePost, and in onCreate of an early script the replay player doesn't exist yet.
local function lrStart(initKind, build)
    if lrStarted then return end
    lrLoad(initKind)
    if not lrReady then return end
    lrStarted = true
    lrRecord(getSongPosition(), initKind, 1)
    if lrReplaying and lrHasData and build then build() end
end

local painSplitChance = 0.1
local painSplitCooldown = 30
local inCutscene = false
local snowAmount = 150
local snowIntensity = 0.2
local chromaticAmount = 0
local coldness = 0
local coldnessRate = 0
local warmingCharges = 10
local warmingCooldown = false
local warmReadyAt = 0      -- song position (ms) when SPACE works again; replaces relying only on the 1s timer
local frostbiteActive = false
local frostbiteEnded = false
local typhlosionDead = false
local pussyMode = false
local pressedRetry = false

-- ===== Typhlosion sync (Psych Online) ======================================================================================
-- Every player on the BF side runs their OWN freezing meter + Typhlosion (SPACE warms you up). Each of them broadcasts
-- "coldness|charges|event|name" (the server adds the sender's ID). Everybody else (the other BF players AND the
-- opponent side) draws one extra Typhlosion + a mini freezing meter per remote player, so the opponent can watch the
-- coldness of every player. Whatever a client receives is also written into its replay (FB_R), so a replay shows the
-- other players' Typhlosions too. SPACE presses (FB_WARM) and Pain Splits (FB_PS) are recorded as well.
local TY_STEP_X = 230         -- every extra Typhlosion is placed this many px to the right of the previous one (tweak to taste)
local FROST_DEBUG = false      -- small "sent / received" counter in the corner while in a room. Set to false once it works
local SEND_EVERY_STEPS = 8    -- how often the coldness is broadcast (it is also sent right away on every warm up)
local remotes, remoteOrder = {}, {}   -- sid -> {i, cold, charges, dead}, and the sids in order of appearance
local replayPussy, replayBF = nil, nil
local lrWarms, lrWarmIdx = {}, 1
local lrSplits, lrSplitIdx = {}, 1
local lrRemoteRows, lrRemoteIdx = {}, 1

local function isBF()
    if lrReplaying and lrHasData and replayBF ~= nil then return replayBF end
    return playsAsBF()
end

local function lrBuildFrost()
    for _, e in ipairs(lrEvents) do
        if e.kind == 'FB_WARM' then table.insert(lrWarms, e.t)
        elseif e.kind == 'FB_PS' then table.insert(lrSplits, e.t)
        elseif e.kind == 'FB_R' then table.insert(lrRemoteRows, { t = e.t, payload = e.payload })
        elseif e.kind == 'FB_CFG' then
            local pu, bf = string.match(e.payload, '^(%d),(%d)$')
            replayPussy, replayBF = pu == '1', bf == '1'
        end
    end
end

local function inRoom()
    return lrOnline and type(_G.isRoomConnected) == 'function' and isRoomConnected()
end

local dbgSent, dbgRecv, dbgOwn, dbgBad = 0, 0, 0, 0
local dbgMade = false
local function updateDebug()
    if not FROST_DEBUG or not inRoom() then return end
    local players = 0
    pcall(function() players = #listPlayers() end)
    local txt = string.format('Typhlosion sync  sent: %d  received: %d (own echo: %d, unreadable: %d)  players: %d  side: %s',
        dbgSent, dbgRecv, dbgOwn, dbgBad, players, playsAsBF() and 'BF' or 'DAD')
    if dbgMade then
        setTextString('frostDebug', txt)
    else
        dbgMade = true
        makeLuaText('frostDebug', txt, 900, 10, 695)
        setTextSize('frostDebug', 14)
        setTextColor('frostDebug', 'AAD6FF')
        setTextBorder('frostDebug', 1, '000000')
        setTextAlignment('frostDebug', 'left')
        setObjectCamera('frostDebug', 'other')
        addLuaText('frostDebug')
    end
end

local function broadcastFrost(ev)
    if lrReplaying or pussyMode or not inRoom() or not playsAsBF() then return end
    local name = 'player'
    local ok, n = pcall(function() return getPlayerSelf().name end)
    if ok and n then name = tostring(n):gsub('|', '/') end
    dbgSent = dbgSent + 1
    updateDebug()
    sendFrostRaw(string.format('%.1f', coldness) .. '|' .. warmingCharges .. '|' .. ev .. '|' .. name)
end

local remoteColors = { 'FFB27A', '9CFFB2', 'D39CFF', 'FF9CC8', 'FFF59C' }

local function ensureRemote(sid, name)
    local r = remotes[sid]
    if r then return r end
    local i = #remoteOrder + 1
    -- the opponent side has no Typhlosion of its own: the first BF player drives the normal one, the rest get extra ones
    local spr = (not isBF() and i == 1) and 'typhlosion' or ('rfTy' .. i)
    r = { i = i, cold = 0, charges = 10, dead = false, name = name, spr = spr }
    remotes[sid] = r
    remoteOrder[i] = sid

    local slot = (isBF() and 1 or 0) + (i - 1)          -- the first Typhlosion/meter slot belongs to the local player (BF side)
    local barX = 110 + 34 * slot - (isBF() and 0 or 65)
    local color = remoteColors[((i - 1) % #remoteColors) + 1]

    makeLuaSprite('rfBG' .. i, '', barX, 185)
    makeGraphic('rfBG' .. i, 10, 325, '133551')
    setObjectCamera('rfBG' .. i, 'hud')
    addLuaSprite('rfBG' .. i)

    makeLuaSprite('rfBar' .. i, '', barX, 185)
    makeGraphic('rfBar' .. i, 10, 325, 'AAD6FF')
    setObjectCamera('rfBar' .. i, 'hud')
    addLuaSprite('rfBar' .. i)
    setProperty('rfBar' .. i .. '.visible', false)

    makeLuaText('rfName' .. i, tostring(name or ('P' .. i)), 120, barX - 8, 515)
    setTextSize('rfName' .. i, 14)
    setTextColor('rfName' .. i, color)
    setTextAlignment('rfName' .. i, 'left')
    setObjectCamera('rfName' .. i, 'hud')
    addLuaText('rfName' .. i)

    if spr ~= 'typhlosion' then
        makeAnimatedLuaSprite(spr, 'characters/gold/TYPHLOSION_MECHANIC', 150 + TY_STEP_X * slot, 990)
        addAnimationByPrefix(spr, 'idle', 'TYPHLOSION MECHANIC', 24, false)
        addAnimationByPrefix(spr, 'fire', 'TYPHLOSION ROAR', 24, false)
        if isBF() then   -- BF players: everybody else's Typhlosion is slightly darkened. Dad side: all look normal
            setProperty(spr .. '.color', getColorFromHex('585858'))
        end
        setObjectOrder(spr, getObjectOrder('boyfriendGroup') + 1)
        addLuaSprite(spr)
        playAnim(spr, 'idle', true)
    end
    return r
end

-- payload: sid|coldness|charges|event|name (event: T = tick, W = warmed up, E = frostbite ended)
local function applyRemote(payload, fromNetwork)
    local sid, cold, charges, ev, name = string.match(payload, '^([^|]*)|([^|]*)|([^|]*)|([^|]*)|(.*)$')
    if fromNetwork then
        if not sid then dbgBad = dbgBad + 1 updateDebug() return end
        if sid == getPlayerSelfSID() then dbgOwn = dbgOwn + 1 updateDebug() return end   -- the server echoed our own message back
        dbgRecv = dbgRecv + 1
        updateDebug()
    end
    if not sid then return end
    if fromNetwork then lrRecord(getSongPosition(), 'FB_R', payload) end   -- recorded so a replay can show them too

    local r = ensureRemote(sid, name)
    local i = r.i
    r.cold, r.charges = tonumber(cold) or 0, tonumber(charges) or 10
    if ev == 'E' then r.cold = 0 end

    local h = math.max(1, 325 * (r.cold / 100))
    setGraphicSize('rfBar' .. i, 10, h)
    setProperty('rfBar' .. i .. '.y', 185 + 325 - getProperty('rfBar' .. i .. '.height'))
    setProperty('rfBar' .. i .. '.visible', r.cold > 0)
    setTextString('rfName' .. i, tostring(name) .. '  ' .. math.max(0, math.floor(r.charges)) .. '/10')

    if ev == 'W' then
        playAnim(r.spr, 'fire', true)
        local hear = not isBF()   -- the opponent side hears the BF players' Typhlosions (BF players only hear their own)
        if hear then playSound('TyphlosionUse', 0.5) end
        if r.charges <= 0 and not r.dead then
            r.dead = true
            if hear then playSound('TyphlosionDeath', 1) end
            doTweenY('rfDeath' .. i, r.spr, getProperty(r.spr .. '.y') + 500, 1.5, 'quadInOut')
        end
    end
end
-- ===========================================================================================================================

function onCreate()
    if lrOnline then
        addHaxeLibrary('GameClient', 'online')
        runHaxeCode([[
            createCallback('sendFrostRaw', function(payload:String) {
                if (GameClient.isConnected()) {
                    GameClient.send('charPlay', ['LRFROST|' + payload, false]);
                }
            });
        ]])
    end
    pussyMode = getModSetting('mechanics') == 'Pussy'

    makeLuaSprite('thermometerBarBG', '', 45, 185)
    makeGraphic('thermometerBarBG', 15, 325, '133551')
    setObjectCamera('thermometerBarBG', 'hud')
    addLuaSprite('thermometerBarBG')

    makeLuaSprite('thermometerBar', '', 45, 185)
    makeGraphic('thermometerBar', 15, 325, 'AAD6FF')
    setObjectCamera('thermometerBar', 'hud')
    addLuaSprite('thermometerBar')
    setProperty('thermometerBar.visible', false)

    makeAnimatedLuaSprite('thermometer', 'UI/base/Thermometer', 10, 170)
    setObjectCamera('thermometer', 'hud')
    addAnimationByPrefix('thermometer', 'stage1', 'Therm1', 24, false)
    addAnimationByPrefix('thermometer', 'stage2', 'Therm2', 24, false)
    addAnimationByPrefix('thermometer', 'stage3', 'Therm3', 24, false)
    addLuaSprite('thermometer', true)

    makeAnimatedLuaSprite('typhlosionThermometer', 'UI/base/TyphlosionVit', 15, 116)
    addAnimationByPrefix('typhlosionThermometer', '-10', 'Typh1 instance ', 24, true)
    addAnimationByPrefix('typhlosionThermometer', '-8', 'Typh2 instance ', 24, true)
    addAnimationByPrefix('typhlosionThermometer', '-6', 'Typh3 instance ', 24, true)
    addAnimationByPrefix('typhlosionThermometer', '-4', 'Typh4 instance ', 24, true)
    addAnimationByPrefix('typhlosionThermometer', '-2', 'Typh5 instance ', 24, true)
    addAnimationByPrefix('typhlosionThermometer', '-0', 'Typh5 instance ', 24, true)
    setObjectCamera('typhlosionThermometer', 'hud')
    addLuaSprite('typhlosionThermometer')
    setObjectOrder('typhlosionThermometer', getObjectOrder('thermometer') - 1)
    playAnim('typhlosionThermometer', '-10', true)
    if pussyMode or not playsAsBF() then
        setProperty('thermometerBarBG.visible', false)
        setProperty('thermometerBar.visible', false)
        setProperty('thermometer.visible', false)
        setProperty('typhlosionThermometer.visible', false)
    end

    makeAnimatedLuaSprite('frostbiteGuide', 'UI/base/hypno/Extras', 0, 0)
    addAnimationByPrefix('frostbiteGuide', 'idle', 'Spacebar', 24, true)
    setObjectCamera('frostbiteGuide', 'hud')
    addLuaSprite('frostbiteGuide', true)
    screenCenter('frostbiteGuide', 'xy')
    setProperty('frostbiteGuide.alpha', 0.0001)

    makeLuaSprite('freakachuJumpscare', 'jumpscares/Pikachu', 0, 0)
    setObjectCamera('freakachuJumpscare', 'other')
    setProperty('freakachuJumpscare.scale.x', 0.5)
    setProperty('freakachuJumpscare.scale.y', 0.5)
    screenCenter('freakachuJumpscare', 'xy')
    setProperty('freakachuJumpscare.alpha', 0.0001)
    addLuaSprite('freakachuJumpscare')

    makeAnimatedLuaSprite('typhlosion', 'characters/gold/TYPHLOSION_MECHANIC', 150, 990)
    addAnimationByPrefix('typhlosion', 'idle', 'TYPHLOSION MECHANIC', 24, false)
    addAnimationByPrefix('typhlosion', 'fire', 'TYPHLOSION ROAR', 24, false)
    setObjectOrder('typhlosion', getObjectOrder('boyfriendGroup') + 1)
    addLuaSprite('typhlosion')

    makeAnimatedLuaSprite('freakachu', 'characters/red/Freakachu', 760, 823)
    scaleObject('freakachu', 1.2, 1.2)
    addAnimationByPrefix('freakachu', 'idle', 'Freakachu IDLE', 24, false)
    addAnimationByPrefix('freakachu', 'painsplit', 'Freakachu PAIN SPLIT', 24, false)
    playAnim('freakachu', 'idle', true)
    setProperty('freakachu.alpha', 0.0001)
    addLuaSprite('freakachu')

    makeAnimatedLuaSprite('summonFreak', 'characters/red/freakachu_entrance', getProperty('dad.x') - 197, getProperty('dad.y') + 138)
    addAnimationByPrefix('summonFreak', 'summon', 'Freakachu entrance instance 1', 24, false)
    scaleObject('summonFreak', 0.76, 0.76)
    setProperty('summonFreak.alpha', 0.0001)
    setObjectOrder('summonFreak', getObjectOrder('dadGroup') + 1)
    addLuaSprite('summonFreak')

    setProperty('skipCountdown', true)

    if shadersEnabled then
        makeLuaSprite('pincushionController')
        makeLuaSprite('chromaticController', '', chromaticAmount)
        makeLuaSprite('snowfallController', '', snowAmount, snowIntensity)
    end

    --addLuaSprite('freakachuJumpscare')

    makeAnimatedLuaSprite('goldDies', 'characters/death/frostbite', 0, 0) -- the wip game over animation. It's sick o.o
    addAnimationByPrefix('goldDies', 'idle', 'gold', 24, false)
    setObjectCamera('goldDies', 'other')
    scaleObject('goldDies', 0.9195, 0.9195)
    setProperty('goldDies.alpha', 0.0001)
    addLuaSprite('goldDies')
end

-- Transport: sendMessage('custom') never arrived on the live server (sent: N / received: 0), so the data rides on the built-in
-- "charPlay" message instead. The server relays it to the other players together with the SENDER'S ID, and we swallow it
-- (Function_Stop) so the game doesn't try to play a non-existent animation on their character.
local FROST_PREFIX = 'LRFROST|'
function onMessageCharPlay(sid, message)
    local first = type(message) == 'table' and (message[1] or message[0]) or nil
    if type(first) ~= 'string' or string.sub(first, 1, #FROST_PREFIX) ~= FROST_PREFIX then
        return Function_Continue
    end
    if not lrReplaying then
        applyRemote(tostring(sid) .. '|' .. string.sub(first, #FROST_PREFIX + 1), true)
    end
    return Function_Stop
end

function onBeatHit()
    if curBeat % 2 == 0 and getProperty('typhlosion.animation.curAnim.finished') then
        playAnim('typhlosion', 'idle', true)
    end
    if curBeat % 2 == 0 then
        for i = 1, #remoteOrder do
            local spr = remotes[remoteOrder[i]].spr
            if spr ~= 'typhlosion' and getProperty(spr .. '.animation.curAnim.finished') then
                playAnim(spr, 'idle', true)
            end
        end
    end
    if curBeat % 2 == 0 then
        if not inCutscene and getProperty('freakachu.animation.curAnim.name') == 'painsplit' and getProperty('freakachu.animation.curAnim.finished') or getProperty('freakachu.animation.curAnim.name') == 'idle' then
            playAnim('freakachu', 'idle', true)
        end
    end
    if curBeat > 175 then
        painSplitChance = painSplitChance + 0.1
        painSplitCooldown = painSplitCooldown - 1
    end
    local doSplit = false
    if lrReplaying then
        -- replay: the recorded Pain Splits happen at the recorded beats instead of being re-rolled
        if lrHasData and lrSplitIdx <= #lrSplits and lrSplits[lrSplitIdx] <= getSongPosition() + 50 then
            lrSplitIdx = lrSplitIdx + 1
            doSplit = true
        end
    elseif curBeat > 175 and not inCutscene and painSplitCooldown <= 0 and getProperty('health') >= 1.25 and getRandomInt(1,2) == 1 then
        doSplit = true
        lrRecord(getSongPosition(), 'FB_PS', 1)
    end
    if doSplit then
        painSplitChance = 0.5
        painSplitCooldown = 30

        if not pussyMode then
            playAnim('freakachu', 'painsplit', true)
            runTimer('painsplit', 0.46)
        end
    end
end

function onCreatePost()
    lrStart('FB_INIT', lrBuildFrost)
    updateDebug()
    if lrReplaying and lrHasData then
        -- a replay shows what the recorded player had, whatever the viewer's own settings are
        if replayPussy ~= nil then pussyMode = replayPussy end
        local show = not pussyMode and replayBF
        setProperty('thermometerBarBG.visible', show)
        setProperty('thermometer.visible', show)
        setProperty('typhlosionThermometer.visible', show)
    elseif not lrReplaying then
        lrRecord(getSongPosition(), 'FB_CFG', (pussyMode and '1' or '0') .. ',' .. (playsAsBF() and '1' or '0'))
    end

    removeLuaScript('scripts/camFollow')

    if shadersEnabled then
        runHaxeCode([[
            game.initLuaShader('pincushion');
            game.initLuaShader('custom/chromaticAberration');
            game.initLuaShader('snowfall');

            var pincushionShader = game.createRuntimeShader('pincushion');
            var chromaticShader = game.createRuntimeShader('custom/chromaticAberration');
            var snowfallShader = game.createRuntimeShader('snowfall');

            game.getLuaObject('pincushionController').shader = pincushionShader;
            game.getLuaObject('chromaticController').shader = chromaticShader;
            game.getLuaObject('snowfallController').shader = snowfallShader;

            game.camGame.setFilters([
                new ShaderFilter(pincushionShader),
                new ShaderFilter(chromaticShader),
                new ShaderFilter(snowfallShader)
            ]);
            game.camOther.setFilters([
                new ShaderFilter(pincushionShader),
                new ShaderFilter(chromaticShader)
            ]);
        ]])
    end

    setProperty('camHUD.alpha', 0)

    callOnLuas('doFlipStage')
end

local xx2 = 700 -- defaults for defaultCamZoom = 0.8
local yy2 = 820
local ofs = 20
local followchars = true

local timeValue = nil
function onUpdate(elapsed)
    -- replay: the other players' Typhlosions/meters, as this client received them while recording
    if lrReplaying and lrHasData then
        while lrRemoteIdx <= #lrRemoteRows and lrRemoteRows[lrRemoteIdx].t <= getSongPosition() do
            applyRemote(lrRemoteRows[lrRemoteIdx].payload, false)
            lrRemoteIdx = lrRemoteIdx + 1
        end
    end
    --debugPrint(coldness)
    if followchars then
        xx2 = 700 + (580 - 700) * (getProperty('defaultCamZoom') - 0.8) / 0.2
        yy2 = 820 + (920 - 820) * (getProperty('defaultCamZoom') - 0.8) / 0.2

        -- coldness goes up to 80
        setProperty('defaultCamZoom', 0.8 + ((coldness * 1.25) / 500))
    end

    if followchars then -- camfollow script
        if getProperty('boyfriend.animation.curAnim.name') == 'singLEFT' then
            triggerEvent('Camera Follow Pos',xx2-ofs,yy2)
        elseif getProperty('boyfriend.animation.curAnim.name') == 'singRIGHT' then
            triggerEvent('Camera Follow Pos',xx2+ofs,yy2)
        elseif getProperty('boyfriend.animation.curAnim.name') == 'singUP' then
            triggerEvent('Camera Follow Pos',xx2,yy2-ofs)
        elseif getProperty('boyfriend.animation.curAnim.name') == 'singDOWN' then
            triggerEvent('Camera Follow Pos',xx2,yy2+ofs)
	    else
            triggerEvent('Camera Follow Pos',xx2,yy2)
        end
    end

    if shadersEnabled then
        timeValue = getSongPosition() / (stepCrochet * 8)
        chromaticAmount = getProperty('chromaticController.x')
        if curBeat > 343 then -- hack fix to make the effects on the last jumpscare look good
            setShaderFloat('pincushionController', 'distort', chromaticAmount / 15)
            setShaderFloat('chromaticController', 'amount', chromaticAmount * 1)
        else
            setShaderFloat('pincushionController', 'distort', chromaticAmount / 3)
            setShaderFloat('chromaticController', 'amount', chromaticAmount * 10)
        end
        setShaderFloat('snowfallController', 'time', timeValue)
        setShaderFloat('snowfallController', 'intensity', getProperty('snowfallController.y'))
        setShaderInt('snowfallController', 'amount', getProperty('snowfallController.x'))
    end

    if not pussyMode and frostbiteActive and not frostbiteEnded then
        if lrReplaying then
            -- replay: SPACE does nothing, the recorded warm ups happen at their recorded times
            while lrHasData and lrWarmIdx <= #lrWarms and lrWarms[lrWarmIdx] <= getSongPosition() do
                lrWarmIdx = lrWarmIdx + 1
                if warmingCharges > 0 then
                    warmUp()
                    doTweenAlpha('hideFrostbiteGuide', 'frostbiteGuide', 0.0001, 0.5, 'cubeInOut')
                end
            end
        elseif keyJustPressed('space') and warmingCharges > 0 and getSongPosition() >= warmReadyAt and not botPlay then
            warmUp()
            doTweenAlpha('hideFrostbiteGuide', 'frostbiteGuide', 0.0001, 0.5, 'cubeInOut')
        end
        -- (this used to set frostbiteEnded = true whenever health hit 0. In Psych Online you can't die, so the mechanic just
        -- stayed switched off for the rest of the song: bar frozen, SPACE dead. Now it only stops draining at 0 health.)
        if not inCutscene and getProperty('camHUD.alpha') == 1 and getHealth() > 0 then
            addHealth(-((coldness / 100) * 0.0025) * (elapsed * 120))
        end
        setGraphicSize('thermometerBar', 15, 325 * (coldness / 100))
        setProperty('thermometerBar.y', 185 + 325 - getProperty('thermometerBar.height'))
        setProperty('thermometerBar.visible', coldness > 0)
        if coldness < 33 then
            playAnim('thermometer', 'stage1', true)
        elseif coldness < 66 then
            playAnim('thermometer', 'stage2', true)
        else
            playAnim('thermometer', 'stage3', true)
        end
        if coldness > 35 and getProperty('frostbiteGuide.alpha') <= 0.0001 then
            if botPlay and not lrReplaying then
                warmUp()
            else
                doTweenAlpha('showFrostbiteGuide', 'frostbiteGuide', 1, 0.5, 'cubeInOut')
            end
        end
        if coldness >= 100 then
            setHealth(-1)
        end
    end

    --setProperty('thermometerBar.scale.y', getSongPosition() / 20000)
end

local time = 1.5
local intensity = 0.75

function onEvent(name, value1, value2)
    if name == 'Start Freeze' or name == 'StartFreeze' then
        if not pussyMode and isBF() then
            frostbiteActive = true
            frostbiteEnded = false
            coldnessRate = 0.01
        end
    elseif name == 'Frostbite End' or name == 'End_Frostbite' then
        frostbiteEnded = true
        frostbiteActive = false
        coldness = 0
        coldnessRate = 0
        warmingCharges = -1
        setProperty('thermometerBar.visible', false)
        broadcastFrost('E')
        if shadersEnabled then
            setProperty('snowfallController.x', 0)
            setProperty('snowfallController.y', 0)
            runHaxeCode([[
                game.camGame.setFilters([
                    new ShaderFilter(game.getLuaObject('pincushionController').shader),
                    new ShaderFilter(game.getLuaObject('chromaticController').shader)
                ]);
            ]])
        end
    elseif name == 'Chromatic Riser' or name == 'Chomatic Riser' then
        local target = tonumber(value1) or 0
        local steps = tonumber(value2) or 0
        doTweenX('chromaticRiser', 'chromaticController', target, (steps * stepCrochet) / 1000, 'cubeIn')
    elseif name == 'Frostbite Change Snow Amount' then
        local target = tonumber(value1) or snowAmount
        local steps = tonumber(value2) or 0
        if value2 == '' then
            setProperty('snowfallController.x', target)
        else
            doTweenX('snowfallAmount', 'snowfallController', target, (steps * stepCrochet) / 1000, 'linear')
        end
    elseif name == 'Frostbite Change Snow Intensity' then
        local target = tonumber(value1) or snowIntensity
        local steps = tonumber(value2) or 0
        if value2 == '' then
            setProperty('snowfallController.y', target)
        else
            doTweenY('snowfallIntensity', 'snowfallController', target, (steps * stepCrochet) / 1000, 'linear')
        end
    end
    if name == 'Hide Fog' then
        doTweenAlpha('fogHide', 'introFog', 0, 5, 'quadIn')
    end
    if name == 'Typhlosion Cry' then
        playAnim('typhlosion', 'fire', true)
    end
    if name == 'Freakachu Summon' then
        setProperty('summonFreak.alpha', 1)
        playAnim('summonFreak', 'summon', true)
        setProperty('dad.visible', false)
        followchars = false
        setProperty('camZooming', false)
        doTweenZoom('camIn', 'camGame', 1.7, 0.6, 'quadOut')
        setProperty('defaultCamZoom', 1.7)
        triggerEvent('Camera Follow Pos', '850', '880')
        runTimer('freak', 0.86)
    end
    if name == 'Change Character' then
        followchars = true
        setProperty('freakachu.alpha', 1)
        playAnim('freakachu', 'idle', true)
        removeLuaSprite('summonFreak', true)
    end
    if name == 'Frostbite End' then
        inCutscene = true
        setProperty('boyfriend.stunned', true)
        setProperty('camGame.alpha', 0)
        setProperty('camHUD.alpha', 0)
        runHaxeCode([[
            FlxG.sound.music.volume = 0;
		    vocals.volume = 0;
        ]])
        if shadersEnabled then
            setProperty('chromaticController.x', 20)
        end
        playSound('Frostbite_ending')
        runTimer('jumpscare', 10.12)
        runTimer('jumpscareEnd', 13.2)
        runTimer('endsong', 13.540)
    end
end

function onTimerCompleted(tag, loops, loopsLeft)
    if tag == 'warmingCooldown' then
        warmingCooldown = false
    end
    if tag == 'freak' then
        doTweenZoom('camIn2', 'camGame', 2.6, 1, 'expoOut')
        triggerEvent('Screen Shake', '0.8, 0.001', '')
        triggerEvent('Camera Follow Pos', '850', '890')
        setProperty('defaultCamZoom', 2.6)
    end
    if tag == 'painsplit' then
        playSound('Frostbite_bite', 1)
        triggerEvent('Play Animation', 'singDOWNmiss', 'bf')
        setProperty('health', getProperty('health') - (0.2 + (getProperty('health') / 2.856)))
    end
    if tag == 'jumpscare' then
        setProperty('freakachuJumpscare.alpha', 1)
        if shadersEnabled then
            triggerEvent('Chromatic Riser', '1', '0')
            triggerEvent('Chromatic Riser', '0.5', tostring(400 / stepCrochet))
        end
        cameraShake('other', 0.008, 3.08)
        doTweenX('shrinkFreakX', 'freakachuJumpscare.scale', 0.325, 0.5, 'expoOut')
        doTweenY('shrinkFreakY', 'freakachuJumpscare.scale', 0.325, 0.5, 'expoOut')
    end
    if tag == 'jumpscareEnd' then
        removeLuaSprite('freakachuJumpscare', true)
    end
    if tag == 'endsong' then
        inCutscene = false
        endSong()
    end
    if tag == 'startMusicLoop' then
        if not pressedRetry then
            playMusic('MtSilverLoop', 1, true)
        end
    end
end

function onStepHit()
    if not pussyMode and frostbiteActive and not frostbiteEnded and curStep % 4 == 0 then
        coldness = math.min(100, coldness + coldnessRate * 100)
    end
    if curStep % SEND_EVERY_STEPS == 0 and not frostbiteEnded then
        broadcastFrost('T')
    end
    if curStep == 695 then
        setProperty('dad.visible', true)
    end
end

function onGameOver()
    if curStep > 1374 then
        return Function_Stop
    end 
end

function onPause()
    if curStep > 1374 then
        return Function_Stop
    end
end

function onEndSong()
    if inCutscene then
        return Function_Stop
    end
    return Function_Continue
end

function warmUp()
    if pussyMode then
        return
    end

    lrRecord(getSongPosition(), 'FB_WARM', 1)
    warmingCharges = warmingCharges - 1
    warmingCooldown = true
    warmReadyAt = getSongPosition() + 1000
    playSound('TyphlosionUse', 0.5)
    playAnim('typhlosion', 'fire', true)
    coldness = math.max(0, coldness - (20 + (warmingCharges * 0.075 * 35)))
    local chargeFrame = math.max(0, math.floor(warmingCharges / 2) * 2)
    playAnim('typhlosionThermometer', '-'..chargeFrame, true)
    if warmingCharges == 0 and not typhlosionDead then
        typhlosionDead = true
        playSound('TyphlosionDeath', 1)
        playAnim('typhlosion', 'fire', true)
        doTweenY('typhlosionDeath', 'typhlosion', getProperty('typhlosion.y') + 500, 1.5, 'quadInOut')
    end
    runTimer('warmingCooldown', 1, 1)
    broadcastFrost('W')
end

function onGameOver()
	openCustomSubstate('gameover', true)

	return Function_Stop
end

function onCustomSubstateCreate(name)
	if name == 'gameover' then
		insertToCustomSubstate('goldDies')

		setProperty('camGame.visible', false)
		setProperty('camHUD.visible', false)

        playSound('frostbitedeathNoise', 2)
        playAnim('goldDies', 'idle', true)
        setProperty('goldDies.alpha', 1)
        runTimer('startMusicLoop', 10)
	end
end

function onCustomSubstateUpdate(name, elapsed)
	if name == 'gameover' then
		if not pressedRetry and keyJustPressed('accept') then
			pressedRetry = true
			playMusic('MtSilverEnd', 1)

			removeLuaSprite('retry')

			doTweenAlpha('camOtherOut', 'camOther', 0, 3, 'expoIn')
		end
		if keyJustPressed('back') then
			exitSong()
		end
	end
end

function onTweenCompleted(tag)
    if tag == 'camOtherOut' then
        restartSong()
    end
end