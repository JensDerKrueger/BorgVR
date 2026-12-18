# borgvr.gsccommands
# Uses the configured assistant profiles. Overwrites matching files below AgentTests.
opendataset 368AF4AC-CD8F-46B5-8C94-1D771EA3FE25
setdir AgentTests
setspeech false
setprompttimeout 300
clearcontext
reset
rendermode tf
waitloaded

test "Skin"
set answer prompt "Zeig mir die Haut."
set status promptstatus
expect $status == completed
set mode getstate renderMode
expect $mode == transfer_function_lighting
screenshot "skin.png"

test "Bones"
prompt "Zeig mir die Knochen."
set status promptstatus
expect $status == completed
set bones gettransferfunction 0
screenshot "bones.png"

test "Teeth"
prompt "Zeig mir die Zähne."
set status promptstatus
expect $status == completed
set teeth gettransferfunction 0
expect $teeth != $bones
screenshot "teeth.png"

test "Back to skin"
prompt "Zeig mir die Haut."
set status promptstatus
expect $status == completed
set skin gettransferfunction 0
expect $skin != $teeth
screenshot "skin-again.png"

test "Same request twice"
prompt "Zeig mir die Haut."
set status promptstatus
expect $status == completed
set again gettransferfunction 0
expect $again == $skin
screenshot "skin-repeat.png"

savetestresults "sequence.csv"
saveconversation "sequence.zip"
