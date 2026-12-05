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

local AllWordsLists = {}

local mechanics = 'Normal'
local canOpenUknowns = true

local actualWord = {}
local actualLetter = 1
local wordObjects = {}

local wordLength = 0
local letterCount = 0

local offset = 20
local timeLimit = 15

local currentWord = ''
local lastStep = -1

local difficulty = 'Normal'
local unknownsOpen = false
local wasReset = true
local openedAt = 0
local openedWord = ''

-- replay: the recorded challenges, in order. Each one = the word, every letter that was typed and how it ended.
local lrChallenges, lrChallengeIdx, lrCur = nil, 0, nil
local function lrBuildChallenges()
	lrChallenges = {}
	for _, e in ipairs(lrEvents) do
		if e.kind == 'UK_WORD' then
			table.insert(lrChallenges, { word = e.payload, keys = {}, keyIdx = 1 })
		elseif lrChallenges[#lrChallenges] then
			local c = lrChallenges[#lrChallenges]
			if e.kind == 'UK_KEY' then table.insert(c.keys, e.t)
			elseif e.kind == 'UK_END' then c.endT = e.t; c.success = e.payload == '1' end
		end
	end
end

-- tell the other Psych Online players how it went (chat message); does nothing offline / in replays
local function announceUnown(success, word, seconds)
	if lrReplaying or not lrOnline or type(_G.isRoomConnected) ~= 'function' or not isRoomConnected() then return end
	if type(_G.sendChatMessage) ~= 'function' then return end
	local tag = (difficulty ~= 'Normal' and difficulty ~= '') and (' [' .. difficulty .. ']') or ''
	if success then
		sendChatMessage('successfully typed "' .. word .. '"' .. tag .. ' in ' .. string.format('%.1f', seconds) .. 's!')
	else
		sendChatMessage('failed to type "' .. word .. '"' .. tag .. '!')
	end
end

function onCreatePost()
	lrStart('UK_INIT', lrBuildChallenges)
end

function onCreate()
	lrStart('UK_INIT', lrBuildChallenges)   -- only does something when the script was added mid-song
	if lrOnline then   -- the online package only exists in Psych Online
		addHaxeLibrary('GameClient', 'online')
		runHaxeCode([[
			createCallback('sendChatMessage', function(message:String) {
				if (GameClient.isConnected()) {
					GameClient.send('chat', message);
				}
			});
		]])
	end
	precacheImage('Mechanics/line')
	precacheImage('Mechanics/Unown_Alphabet')

	AllWordsLists.Normal = stringSplit(getTextFromFile('WordUnknow/Normal.txt'), '\n')
	AllWordsLists.Hard = stringSplit(getTextFromFile('WordUnknow/Hard.txt'), '\n')
	AllWordsLists.Rare = stringSplit(getTextFromFile('WordUnknow/Rare.txt'), '\n')
	AllWordsLists.Impossible = stringSplit(getTextFromFile('WordUnknow/Impossible.txt'), '\n')
	AllWordsLists.Hell = stringSplit(getTextFromFile('WordUnknow/Hell.txt'), '\n')
	AllWordsLists.Missingno = stringSplit(getTextFromFile('WordUnknow/Missingno.txt'), '\n')
	AllWordsLists.Brimstone = stringSplit(getTextFromFile('WordUnknow/Brimstone.txt'), '\n')

	mechanics = getModSetting('mechanics') or 'Normal'

	if mechanics == 'Pussy' then
		canOpenUknowns = false
	end

	if (songName == 'Missingno' or songName == 'Brimstone') and mechanics ~= 'Hell' then
		canOpenUknowns = false
	end

	UnkownBotplay = false
end

function onEvent(eventName, value1, value2)
	if eventName ~= 'Uknowns' then
		return
	end

	-- a replay shows what the recorded player had: the viewer's own mechanics setting / side don't matter
	if not (lrReplaying and lrHasData) and (not playsAsBF() or not canOpenUknowns) then
		return
	end

	timeLimit = tonumber(value1) or 15
	currentWord = value2 ~= '' and string.upper(stringTrim(value2)) or ''

	openUknowns()
end

function chooseDifficulty()
	if mechanics == 'Hell' then
		if songName == 'Missingno' then
			return 'Missingno'
		elseif songName == 'Brimstone' then
			return 'Brimstone'
		end

		return 'Hell'
	end

	if dadName == 'gold-headless' then
		return 'Hard'
	end

	local chance = getRandomInt(0, 10)

	if chance == 1 then
		difficulty = 'Hard'

		if getRandomInt(0, 10) == 1 then
			difficulty = 'Rare'

			if getRandomInt(0, 10) == 1 then
				difficulty = 'Impossible'
			end
		end

		return difficulty
	end

	return 'Normal'
end

function openUknowns()
	if unknownsOpen then
		return
	end

	local recorded = nil
	if lrReplaying and lrHasData then
		lrChallengeIdx = lrChallengeIdx + 1
		recorded = lrChallenges and lrChallenges[lrChallengeIdx] or nil
		if not recorded then   -- nothing was recorded for this one (the recorded player had the mechanic off)
			return
		end
		lrCur = recorded
	end

	unknownsOpen = true
	wasReset = getProperty('canReset')
	setProperty('canReset', false)

	difficulty = recorded and 'Normal' or chooseDifficulty()

	local finalWord = currentWord
	if recorded then finalWord = recorded.word end

	if finalWord == '' then
		local words = AllWordsLists[difficulty]

		if words and #words > 0 then
			finalWord = stringTrim(words[getRandomInt(1, #words)])
		else
			finalWord = 'NOT FOUND'
		end
	end

	currentWord = ''
	openedAt = getSongPosition()
	openedWord = string.upper(finalWord)
	lrRecord(openedAt, 'UK_WORD', openedWord)

	actualWord = stringSplit(string.upper(finalWord), '')
	actualLetter = 1
	wordLength = 0
	letterCount = 0

	makeLuaSprite('BackUknowns', '', 0, 0)
	makeGraphic('BackUknowns', screenWidth, screenHeight, 'FF0000')
	setObjectCamera('BackUknowns', 'other')
	setProperty('BackUknowns.alpha', 0.4)
	addLuaSprite('BackUknowns', true)

	for i, letter in ipairs(actualWord) do
		makeLetter(letter)
	end

	positionWord()

	makeLuaText('UnknownTimer', tostring(timeLimit), 0, 0, 0)
	setTextSize('UnknownTimer', 32)
	setTextFont('UnknownTimer', 'metro.otf')
	setTextBorder('UnknownTimer', 0, 'FFFFFF')
	setTextAlignment('UnknownTimer', 'center')
	setObjectCamera('UnknownTimer', 'other')
	screenCenter('UnknownTimer', 'xy')
	addLuaText('UnknownTimer')

	lastStep = curStep
	runTimer('UnknownTimes', crochet / 1000, timeLimit)
end

function makeLetter(letter)
	local id = 'UknownLetter' .. letterCount

	makeAnimatedLuaSprite(id, 'Mechanics/Unown_Alphabet', 0, 0)
	addAnimationByPrefix(id, 'idle', letter, 24, true)
	playAnim(id, 'idle', true)
	setObjectCamera(id, 'other')

	local realScale = math.max(0.2, 1 - (0.05 * #actualWord))
	scaleObject(id, realScale, realScale)

	screenCenter(id, 'y')
	setProperty(id .. '.y', getProperty(id .. '.y') - 100)

	if letter == ' ' then
		setProperty(id .. '.visible', false)
	else
		local line = 'UknownLine' .. letterCount

		makeLuaSprite(line, 'Mechanics/line', 0, 0)
		setObjectCamera(line, 'other')
		scaleObject(line, realScale, realScale)

		local lineWidth = getProperty(id .. '.width')
		local lineHeight = getProperty(line .. '.height') * realScale

		setGraphicSize(line, lineWidth, lineHeight)
		screenCenter(line, 'xy')
		setProperty(line .. '.y', getProperty(line .. '.y') + 200)

		addLuaSprite(line, true)

		wordObjects[#wordObjects + 1] = {
			letter = id,
			line = line
		}
	end

	addLuaSprite(id, true)

	if letter == ' ' then
		wordObjects[#wordObjects + 1] = {
			letter = id,
			line = nil
		}
	end

	letterCount = letterCount + 1
end

function positionWord()
	wordLength = 0

	for i, object in ipairs(wordObjects) do
		if luaSpriteExists(object.letter) then
			wordLength = wordLength + getProperty(object.letter .. '.width')

			if i < #wordObjects then
				wordLength = wordLength + offset
			end
		end
	end

	for i, object in ipairs(wordObjects) do
		if luaSpriteExists(object.letter) then
			local x = screenWidth / 2 - wordLength / 2

			if i > 1 then
				local previous = wordObjects[i - 1].letter
				x = getProperty(previous .. '.x') + getProperty(previous .. '.width') + offset
			end

			setProperty(object.letter .. '.x', x)

			if object.line and luaSpriteExists(object.line) then
				setProperty(object.line .. '.x', x)
			end
		end
	end
end

function onUpdate(elapsed)
	if not unknownsOpen then
		return
	end

	local letter = actualWord[actualLetter]

	if not letter then
		closeUknowns()
		return
	end

	if letter == ' ' then
		actualLetter = actualLetter + 1
		return
	end

	-- replay: type the recorded letters at their recorded times; the keyboard and the bot are ignored
	if lrReplaying and lrHasData then
		local c = lrCur
		while c and unknownsOpen and c.keyIdx <= #c.keys and c.keys[c.keyIdx] <= getSongPosition() do
			c.keyIdx = c.keyIdx + 1
			while actualWord[actualLetter] == ' ' do actualLetter = actualLetter + 1 end
			correctLetter(actualLetter)
		end
		-- how it ended comes from the recording, not from this replay's own timer
		if c and unknownsOpen and c.endT and c.endT <= getSongPosition() then
			closeUknowns(c.success)
			if not c.success then setHealth(-2) end
		end
		return
	end

	if keyboardJustPressed(letter) and letter ~= '?' and letter ~= '!' then
		correctLetter(actualLetter)
		return
	end

	if letter == '!' then
		if keyboardJustPressed('ONE') and keyboardPressed('SHIFT') then
			correctLetter(actualLetter)
			return
		end
	elseif letter == '?' then
		if (keyboardPressed('SLASH') or keyboardPressed('MINUS')) and keyboardPressed('SHIFT') then
			correctLetter(actualLetter)
			return
		end
	end

	if (botPlay or UnkownBotplay) and lastStep ~= curStep then
		correctLetter(actualLetter)
		lastStep = curStep
	end
end

function correctLetter(letter)
	lrRecord(getSongPosition(), 'UK_KEY', actualWord[letter] or '?')
	local object = wordObjects[letter]

	if object and object.line and luaSpriteExists(object.line) then
		removeLuaSprite(object.line, true)
	end

	actualLetter = actualLetter + 1

	if actualLetter > #actualWord then
		closeUknowns()
	end
end

function closeUknowns(success)
	if not unknownsOpen then
		return
	end

	if success == nil then success = true end   -- finished the word
	lrRecord(getSongPosition(), 'UK_END', success and 1 or 0)
	announceUnown(success, openedWord, (getSongPosition() - openedAt) / 1000)

	cancelTimer('UnknownTimes')

	removeLuaSprite('BackUknowns', true)
	removeLuaText('UnknownTimer', true)

	for _, object in ipairs(wordObjects) do
		if luaSpriteExists(object.letter) then
			removeLuaSprite(object.letter, true)
		end

		if object.line and luaSpriteExists(object.line) then
			removeLuaSprite(object.line, true)
		end
	end

	wordObjects = {}
	actualWord = {}
	actualLetter = 1
	wordLength = 0
	letterCount = 0
	unknownsOpen = false

	inputLock = true
	runTimer('UnknownInputLock', 0.1)
end

function onTimerCompleted(tag, loops, loopsLeft)
	if tag == 'UnknownInputLock' then
		setProperty('canReset', wasReset)
		return
	end

	if tag ~= 'UnknownTimes' then
		return
	end

	if lrReplaying and lrHasData then
		-- the recording decides the result; this timer only draws the countdown
		if loopsLeft > 0 then setTextString('UnknownTimer', tostring(loopsLeft)) end
		return
	end

	if loopsLeft == 0 then
		closeUknowns(false)
		setHealth(-2)
	else
		setTextString('UnknownTimer', tostring(loopsLeft))
	end
end

function onPause()
	if unknownsOpen then
		return Function_Stop
	end
end