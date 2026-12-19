-- One v5 observation with a single legal action (wait), then a terminal frame.
local host, port = "127.0.0.1", 49872
local binary = assert(os.getenv("WAR1GUS_AI_BINARY"))
local server = assert(io.popen(string.format("%q --host %s --port %d", binary, host, port), "w"))
local handle = assert(AiProcessorSetup(host, port))
local state = {
   5, 0, 0, 100, 500, 500, 20, 4, 128, 128, 1, 1, 1000, 1000, 500, 500, 0, 0, 0, 0, 0, 0,
   1, 0x1235, 1, 1, 20, 20, 60, 60, 400, 0, 0, 0, 1, 4, 0, 0, 0, 0, 0,
}
for i = 1, 13 do table.insert(state, 0) end
local action, sequence = AiProcessorStep(handle, 0, state, 1)
assert(action == 1 and sequence == 0)
state[12] = 0
for i = 1, 13 do table.remove(state) end
assert(AiProcessorEnd(handle, 0, state))
server:write("stop\n")
assert(server:close())
print("AI decision received")
os.exit(0)
