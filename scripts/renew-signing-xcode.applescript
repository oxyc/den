on mobileModel(modelName)
	return modelName starts with "iPhone" or modelName starts with "iPad" or modelName starts with "iPod"
end mobileModel

on chooseDestinationIndex(platformName, requestedDeviceID, candidates)
	set genericChoice to 0
	set otherChoice to 0
	repeat with candidateIndex from 1 to count of candidates
		set candidate to item candidateIndex of candidates
		if candidatePlatform of candidate is platformName then
			if requestedDeviceID is not "" then
				if candidateID of candidate is requestedDeviceID then return candidateIndex
			else if candidateGeneric of candidate then
				if genericChoice is 0 then set genericChoice to candidateIndex
			else if platformName is not "iphoneos" then
				return candidateIndex
			else if my mobileModel(candidateModel of candidate) then
				return candidateIndex
			else if otherChoice is 0 then
				set otherChoice to candidateIndex
			end if
		end if
	end repeat
	if requestedDeviceID is not "" then return 0
	if genericChoice is not 0 then return genericChoice
	return otherChoice
end chooseDestinationIndex

on assertChoice(label, expected, platformName, requestedDeviceID, candidates)
	set actual to my chooseDestinationIndex(platformName, requestedDeviceID, candidates)
	if actual is not expected then error label & " selected " & actual & ", expected " & expected
end assertChoice

on runSelfTests()
	set macFirst to {{candidatePlatform:"iphoneos", candidateID:"MAC", candidateModel:"MacBook Pro", candidateGeneric:false}, {candidatePlatform:"iphoneos", candidateID:"PHONE", candidateModel:"iPhone 15 Pro", candidateGeneric:false}, {candidatePlatform:"iphoneos", candidateID:"GENERIC", candidateModel:"GenericiOS", candidateGeneric:true}}
	my assertChoice("Mac-first physical preference", 2, "iphoneos", "", macFirst)
	my assertChoice("requested device", 2, "iphoneos", "PHONE", macFirst)
	my assertChoice("missing requested device", 0, "iphoneos", "MISSING", macFirst)
	set genericOnly to {{candidatePlatform:"iphoneos", candidateID:"GENERIC", candidateModel:"GenericiOS", candidateGeneric:true}}
	my assertChoice("generic iOS fallback", 1, "iphoneos", "", genericOnly)
	set macAndGeneric to {{candidatePlatform:"iphoneos", candidateID:"MAC", candidateModel:"MacBook Pro", candidateGeneric:false}, {candidatePlatform:"iphoneos", candidateID:"GENERIC", candidateModel:"GenericiOS", candidateGeneric:true}}
	my assertChoice("generic before Designed-for-iPad Mac", 2, "iphoneos", "", macAndGeneric)
	set tvPhysical to {{candidatePlatform:"appletvos", candidateID:"TV", candidateModel:"Apple TV 4K", candidateGeneric:false}, {candidatePlatform:"appletvos", candidateID:"TV-GENERIC", candidateModel:"GenerictvOS", candidateGeneric:true}}
	my assertChoice("physical tvOS preference", 1, "appletvos", "", tvPhysical)
	set tvGeneric to {{candidatePlatform:"appletvos", candidateID:"TV-GENERIC", candidateModel:"GenerictvOS", candidateGeneric:true}}
	my assertChoice("generic tvOS fallback", 1, "appletvos", "", tvGeneric)
	return "destination selector self-test passed"
end runSelfTests

on posixOf(f)
	return POSIX path of f
end posixOf

on run argv
	if count of argv is 1 and item 1 of argv is "--self-test" then return my runSelfTests()
	if count of argv is not 4 then error "Expected project, scheme, platform and optional device identifier"
	set projectPath to item 1 of argv
	set schemeName to item 2 of argv
	set platformName to item 3 of argv
	set requestedDeviceID to item 4 of argv
	-- A cold Xcode launch, or the one-time "allow to control Xcode" prompt, outlasts the 2-minute default.
	with timeout of 1800 seconds
		tell application "Xcode"
			open POSIX file projectPath
			set doc to missing value
			repeat 240 times
				-- Windows left open on a deleted checkout have no readable file and are skipped.
				repeat with d in workspace documents
					try
						if my posixOf(file of d) starts with projectPath then set doc to d
					end try
				end repeat
				if doc is not missing value then
					if loaded of doc then exit repeat
				end if
				delay 0.5
			end repeat
			if doc is missing value or (loaded of doc) is false then error "Xcode did not finish opening " & projectPath
			set active scheme of doc to scheme schemeName of doc
			set destinations to run destinations of doc
			set candidates to {}
			repeat with destination in destinations
				set targetDevice to device of destination
				set end of candidates to {candidatePlatform:(platform of destination), candidateID:(device identifier of targetDevice), candidateModel:(device model of targetDevice), candidateGeneric:(generic of targetDevice)}
			end repeat
			set chosenIndex to my chooseDestinationIndex(platformName, requestedDeviceID, candidates)
			if requestedDeviceID is not "" and chosenIndex is 0 then error "No " & platformName & " run destination for device " & requestedDeviceID
			if chosenIndex is 0 then error "No " & platformName & " run destination in Xcode"
			set chosen to item chosenIndex of destinations
			set active run destination of doc to chosen
			set outcome to build doc
			repeat until completed of outcome
				delay 1
			end repeat
			if (status of outcome as text) is not "succeeded" then
				error "Build " & (status of outcome as text) & ": " & (error message of outcome as text)
			end if
			return "Built " & schemeName & " for " & (name of chosen)
		end tell
	end timeout
end run
