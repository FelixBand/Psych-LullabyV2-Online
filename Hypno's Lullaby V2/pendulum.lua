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

local hitWindow = 12
local mechanics = 'Normal'

local canHit = false
local cutscened = false
local hypnoPendulum = false
local isHypno = false
local pendulumMechanicDisabled = false
local tranceDisabled = false

local pendOffX = 0
local pendOffY = 0

local psyshockCooldown = 80

local offsets = {
	idle = {
		[0] = {814, 264},
		[1] = {814, 264},
		[2] = {813, 270},
		[3] = {813, 270},
		[4] = {813, 266},
		[5] = {813, 263},
		[6] = {814, 255},
		[7] = {811, 251},
		[8] = {809, 249},
		[9] = {809, 249}
	},

	singLEFT = {
		[0] = {775, 336},
		[1] = {790, 351},
		[2] = {826, 366},
		[3] = {830, 378},
		[4] = {830, 378},
		[5] = {831, 393},
		[6] = {831, 393},
		[7] = {832, 396}
	},

	singRIGHT = {
		[0] = {866, 609},
		[1] = {866, 609},
		[2] = {866, 609},
		[3] = {858, 612},
		[4] = {881, 610},
		[5] = {901, 597},
		[6] = {903, 590},
		[7] = {908, 586}
	},

	singUP = {
		[0] = {638, -300},
		[1] = {675, -267},
		[2] = {681, -257},
		[3] = {694, -249},
		[4] = {696, -241},
		[5] = {705, -237},
		[6] = {709, -236},
		[7] = {709, -236},
		[8] = {711, -234}
	},

	singDOWN = {
		[0] = {700, 222},
		[1] = {705, 237},
		[2] = {692, 220},
		[3] = {687, 213},
		[4] = {687, 213},
		[5] = {690, 220},
		[6] = {689, 227},
		[7] = {680, 242},
		[8] = {679, 243},
		[9] = {673, 253}
	},

	psyshock = {
		[0] = {737, 386},
		[1] = {713, 396},
		[2] = {706, 394},
		[3] = {708, 392},
		[4] = {709, 391},
		[5] = {709, 391},
		[6] = {709, 405},
		[7] = {703, 416}
	}
}

function destroyPendulum()
	stopSound('trance')

	removeLuaSprite('pendulum', true)
	removeLuaSprite('pendulumTrail', true)
	removeLuaSprite('daFlash', true)
	removeLuaSprite('trance', true)
	removeLuaSprite('psyshockParticle', true)
	removeLuaSprite('tutorial', true)
	removeLuaSprite('pendFeedback', true)
end

local function swingDuration()
	return (stepCrochet / 1000) * getVar('swingTime')
end

local function setPendulumOffset()
	if not hypnoPendulum then
		return
	end

	local anim = getProperty('dad.animation.curAnim.name')
	local frame = getProperty('dad.animation.curAnim.curFrame')
	local data = offsets[anim]

	if not data then
		return
	end

	local offset = data[frame]

	if not offset then
		local highestFrame = 0

		for frameID in pairs(data) do
			if frameID > highestFrame then
				highestFrame = frameID
			end
		end

		offset = data[highestFrame]
	end

	pendOffX = offset[1]
	pendOffY = offset[2]
end

-- replay: the recorded presses (time + whether it was a hit), in order
local lrPresses, lrPressIdx = {}, 1

local function lrBuildPresses()
	for _, e in ipairs(lrEvents) do
		if e.kind == 'PD_PRESS' then
			table.insert(lrPresses, { t = e.t, hit = e.payload == '1' })
		end
	end
end

function onCreatePost()
	lrStart('PD_INIT', lrBuildPresses)
end

function onCreate()
	lrStart('PD_INIT', lrBuildPresses)   -- only does something when the script was added mid-song
	mechanics = getModSetting('mechanics')
	setVar('swingTime', 4)

	if mechanics == 'Pussy' then
		close()
		return
	elseif mechanics == 'Hell' then
		setVar('swingTime', 2)
	end

	hypnoPendulum = dadName == 'hypno'
	isHypno = not playsAsBF() and hypnoPendulum
	pendulumMechanicDisabled = not playsAsBF()
		and (dadName == 'hypno' or dadName == 'hypno-two' or dadName == 'abomination-hypno' or dadName == 'abomination-hypno-bf')
	tranceDisabled = pendulumMechanicDisabled or botPlay

	local pendulumImage = hypnoPendulum and 'UI/base/hypno/Pendelum' or 'UI/base/hypno/Pendelum_Phase2'
	local pendulumAnim = hypnoPendulum and 'Pendelum instance 1' or 'pendulum Phase 2'

	makeAnimatedLuaSprite('pendulumTrail', pendulumImage, 0, 0)
	addAnimationByPrefix('pendulumTrail', 'idle', pendulumAnim, 24, true)

	if hypnoPendulum then
		scaleObject('pendulumTrail', 1.2, 1.2)
	else
		setProperty('pendulumTrail.origin.x', 65)
		setProperty('pendulumTrail.origin.y', 0)
	end

	updateHitbox('pendulumTrail')
	setProperty('pendulumTrail.origin.x', 65)
	setProperty('pendulumTrail.origin.y', 0)

	if hypnoPendulum then
		addLuaSprite('pendulumTrail', true)
	else
		setObjectCamera('pendulumTrail', 'other')
		setProperty('pendulumTrail.x', (screenWidth / 2) - (getProperty('pendulumTrail.width') / 2))
		setProperty('pendulumTrail.y', 0)
		addLuaSprite('pendulumTrail', true)
	end

	setProperty('pendulumTrail.alpha', 0)

	makeAnimatedLuaSprite('pendulum', pendulumImage, 0, 0)
	addAnimationByPrefix('pendulum', 'idle', pendulumAnim, 24, true)

	if hypnoPendulum then
		scaleObject('pendulum', 1.2, 1.2)
		setProperty('pendulum.angle', -9)
		updateHitbox('pendulum')
		setProperty('pendulum.origin.x', 65)
		setProperty('pendulum.origin.y', 0)
		addLuaSprite('pendulum', true)
	else
		updateHitbox('pendulum')
		setObjectCamera('pendulum', 'other')
		setProperty('pendulum.origin.x', 65)
		setProperty('pendulum.origin.y', 0)
		setProperty('pendulum.x', (screenWidth / 2) - (getProperty('pendulum.width') / 2))
		setProperty('pendulum.y', 0)
		addLuaSprite('pendulum', true)
	end

	makeLuaSprite('daFlash', '', 0, 0)
	makeGraphic('daFlash', screenWidth, screenHeight, 'FFAFC1')
	setObjectCamera('daFlash', 'other')
	addLuaSprite('daFlash')
	setProperty('daFlash.alpha', 0)

	makeAnimatedLuaSprite('trance', 'UI/base/hypno/StaticHypno', -5, 0)
	addAnimationByPrefix('trance', 'idle', 'StaticHypno', 24, true)
	setObjectCamera('trance', 'other')
	setProperty('trance.alpha', 0)
	scaleObject('trance', 0.56, 0.49)
	addLuaSprite('trance')

	makeAnimatedLuaSprite('psyshockParticle', 'UI/base/hypno/Psyshock', 1250, 400)
	addAnimationByPrefix('psyshockParticle', 'spark', 'Full Psyshock Particle', 24, false)
	setProperty('psyshockParticle.alpha', 0.0001)
	addLuaSprite('psyshockParticle')

	makeAnimatedLuaSprite('tutorial', 'UI/base/hypno/Extras', 0, 0)
	addAnimationByPrefix('tutorial', 'tap', 'Spacebar', 24, false)
	setObjectCamera('tutorial', 'other')
	screenCenter('tutorial', 'xy')
	setProperty('tutorial.y', getProperty('tutorial.y') + 60)
	setProperty('tutorial.alpha', pendulumMechanicDisabled and 0 or 0.0001)
	addLuaSprite('tutorial')

	makeAnimatedLuaSprite('pendFeedback', 'UI/base/hypno/Extras', 0, 0)
	addAnimationByPrefix('pendFeedback', 'nice', 'Checkmark', 24, false)
	addAnimationByPrefix('pendFeedback', 'bad', 'X finished', 24, false)
	setObjectCamera('pendFeedback', 'other')
	screenCenter('pendFeedback', 'xy')
	setProperty('pendFeedback.y', getProperty('pendFeedback.y') + 60)
	setProperty('pendFeedback.alpha', pendulumMechanicDisabled and 0 or 0.0001)
	addLuaSprite('pendFeedback')

	if pendulumMechanicDisabled and not hypnoPendulum then
		setProperty('pendulum.alpha', 0)
		setProperty('pendulumTrail.alpha', 0)
	end

	if tranceDisabled then
		setProperty('trance.alpha', 0)
	end
end

function reset()
	if cutscened or getVar('pausePendulum') or (pendulumMechanicDisabled and not hypnoPendulum) then
		return
	end

	cancelTween('pend0')
	cancelTween('pend1')
	cancelTween('pend2')
	cancelTween('pend3')

	local startAngle = hypnoPendulum and -9 or 0
	local swingAngle = hypnoPendulum and 40 + -9 or 30

	setProperty('pendulum.angle', startAngle)
	doTweenAngle('pend1', 'pendulum', startAngle + swingAngle, swingDuration(), 'quadOut')
end

function onBeatHit()
	if curBeat % getVar('swingTime') == 0 then
		reset()
	end

	if not pendulumMechanicDisabled and curBeat % (getVar('swingTime') / 2) == 0 then
		playAnim('tutorial', 'tap', true)
	end
end

function pendFeedback(feedback)
	setProperty('pendFeedback.alpha', 1)

	if feedback == 0 then
		playAnim('pendFeedback', 'nice', true)
	else
		playAnim('pendFeedback', 'bad', true)
	end
end

function onTweenCompleted(tag)
	local swingAngle = hypnoPendulum and 40 + -9 or 30

	if tag == 'pend0' then
		doTweenAngle('pend1', 'pendulum', getProperty('pendulum.angle') + swingAngle, swingDuration(), 'quadOut')
	elseif tag == 'pend1' then
		doTweenAngle('pend2', 'pendulum', getProperty('pendulum.angle') - swingAngle, swingDuration(), 'quadIn')

		if canHit and not pendulumMechanicDisabled then
			lose()
			pendFeedback(1)
		end

		canHit = not pendulumMechanicDisabled
	elseif tag == 'pend2' then
		doTweenAngle('pend3', 'pendulum', getProperty('pendulum.angle') - swingAngle, swingDuration(), 'quadOut')
	elseif tag == 'pend3' then
		doTweenAngle('pend0', 'pendulum', getProperty('pendulum.angle') + swingAngle, swingDuration(), 'quadIn')

		if canHit and not pendulumMechanicDisabled then
			lose()
			pendFeedback(1)
		end

		canHit = not pendulumMechanicDisabled
	end
end

function lose()
	if cutscened or tranceDisabled then
		return
	end

	local alpha = getProperty('trance.alpha') + 0.05
	setProperty('trance.alpha', alpha)
	
	if getProperty('boyfriend.animOffsets.idle-hypnotised1', true) ~= null then -- if your character has at least an idle-hypnotised1 anim, you can use it!
		if alpha > 0.8 then
			triggerEvent('Alt Idle Animation', 'bf', '-hypnotised2')
		elseif alpha > 0.4 then
			triggerEvent('Alt Idle Animation', 'bf', '-hypnotised1')
		end
	end

	if alpha >= 1 then
		if playsAsBF() then
			setProperty('health', -1)
		else
			setProperty('health', 3)
		end
	end

	tranceSound()
end

function tranceSound()
	if tranceDisabled then
		stopSound('trance')
		return
	end

	stopSound('trance')
	playSound('TranceStatic', (getProperty('trance.alpha') * 1.1) - 0.35, 'trance')
end

function onSongStart()
	if not pendulumMechanicDisabled then
		doTweenAlpha('tutorialIn', 'tutorial', 1, 0.5, 'linear')
		runTimer('tutorialFadeOut', (stepCrochet * 64) / 1000)
	end

	local startAngle = hypnoPendulum and -9 or 0
	local swingAngle = hypnoPendulum and 40 + -9 or 30

	if not pendulumMechanicDisabled or hypnoPendulum then
		doTweenAngle('pend1', 'pendulum', startAngle + swingAngle, swingDuration(), 'quadOut')
	end

	if not tranceDisabled then
		playSound('TranceStatic', 0, 'trance')
	end
end

function onStepHit()
	if psyshockCooldown <= 0 then
		if not getVar('pausePendulum') then
			if isHypno then
				psyshockCooldown = psyshockCalculate(110, 65)
			else
				psyshockCooldown = psyshockCalculate(75, 40)
			end
			debugPrint(psyshockCooldown)

			playSound('Psyshock', 1)

			setProperty('daFlash.alpha', 1)
			doTweenAlpha('flashOut', 'daFlash', 0, 1, 'linear')

			setProperty('psyshockParticle.alpha', 1)
			playAnim('psyshockParticle', 'spark', true)

			if hypnoPendulum then
				setProperty('psyshockParticle.x', getProperty('dad.x') + 840)
				setProperty('psyshockParticle.y', getProperty('dad.y') - 30)
				triggerEvent('Play Animation', 'psyshock', 'dad')
			end

			lose()
		end
	else
		psyshockCooldown = psyshockCooldown - 1
	end
end

function psyshockCalculate(startingValue, endingValue)
	return math.floor(startingValue + (endingValue - startingValue) * (getSongPosition() / songLength))
end

function onTimerCompleted(tag)
	if tag == 'tutorialFadeOut' then
		doTweenAlpha('tutorialOut', 'tutorial', 0, 0.5, 'linear')
	end
end

function onUpdate(elapsed)
	if hypnoPendulum then
		setPendulumOffset()

		setProperty('pendulum.x', getProperty('dad.x') + 2 + pendOffX)
		setProperty('pendulum.y', getProperty('dad.y') + 10 + pendOffY)
	end

	if pendulumMechanicDisabled or curBeat <= 0 or getVar('pausePendulum') then
		return
	end

	if lrReplaying then
		-- watching a replay: the keyboard does nothing. The recorded presses are replayed at their recorded time with the
		-- recorded result, so the viewer sees exactly the hits and misses of the original run.
		if lrHasData then
			while lrPressIdx <= #lrPresses and lrPresses[lrPressIdx].t <= getSongPosition() do
				local press = lrPresses[lrPressIdx]
				lrPressIdx = lrPressIdx + 1
				resolvePress(press.hit)
			end
		end
		return
	end

	if not getPropertyFromClass('flixel.FlxG', 'keys.justPressed.SPACE') then
		return
	end

	local angle = getProperty('pendulum.angle')

	if hypnoPendulum then
		angle = angle - (-9)
	end

	local hit = angle > -hitWindow and angle < hitWindow
	lrRecord(getSongPosition(), 'PD_PRESS', hit and 1 or 0)
	resolvePress(hit)
end

-- the effect of one press (a hit or a miss); shared by live play and replays
function resolvePress(hit)
	if hit then
		if hypnoPendulum then
			setProperty('pendulumTrail.x', getProperty('pendulum.x'))
			setProperty('pendulumTrail.y', getProperty('pendulum.y'))
		end

		setProperty('pendulumTrail.angle', getProperty('pendulum.angle'))
		setProperty('pendulumTrail.alpha', 1)
		doTweenAlpha('trailFade', 'pendulumTrail', 0, 0.15, 'linear')

		local alpha = getProperty('trance.alpha') - 0.075
		setProperty('trance.alpha', alpha)

		if boyfriendName == 'gf' and alpha < 0.4 then
			triggerEvent('Alt Idle Animation', 'bf', '')
		end

		tranceSound()
		canHit = false
		pendFeedback(0)
	else
		lose()
		pendFeedback(1)
	end
end

function onGameOver()
	stopSound('trance')
end

function onPause()
	stopSound('trance')
end

function onResume()
	tranceSound()
end

function onEndSong()
	destroyPendulum()
	close()
	return Function_Continue
end