--!strict

local Harness = {}

function Harness.New(Engine: any, Fake: any)
	local totals = { Run = 0, Passed = 0, Failed = 0 }
	local function test(name: string, run: () -> ())
		local results = table.pack(pcall(run))
		totals.Run += 1
		if results[1] then
			totals.Passed += 1
			print("[PASS]", name)
		else
			totals.Failed += 1
			print("[FAIL]", name, results[2])
		end
	end
	local function equal(actual: any, expected: any)
		assert(actual == expected, ("expected %s, got %s"):format(tostring(expected), tostring(actual)))
	end
	local function throws(run: () -> ())
		local isSuccessful = pcall(run)
		assert(not isSuccessful, "expected failure")
	end
	local function summary()
		assert(totals.Run > 0, "no cases registered")
		print(("[SUMMARY] %d run, %d passed, %d failed"):format(totals.Run, totals.Passed, totals.Failed))
		return totals
	end
	return { Test = test, Equal = equal, Throws = throws, Summary = summary, Engine = Engine, Fake = Fake }
end

return Harness
