# borgvr.gsccommands
# Uses the configured assistant profiles. Overwrites matching files below AgentTests.
opendataset 368AF4AC-CD8F-46B5-8C94-1D771EA3FE25
setdir AgentTests
setspeech false
setprompttimeout 300
clearcontext
reset
rendermode iso
isovalueNormalized 0.65
waitloaded

test "Preserve ISO for skin"
prompt "Zeig mir die Haut."
set status promptstatus
expect $status == completed
set mode getstate renderMode
expect $mode == isovalue
set skin getstate normalizedIsoValue
screenshot "iso-skin.png"

test "Bones from ISO"
prompt "Zeig mir die Knochen."
set status promptstatus
expect $status == completed
set mode getstate renderMode
if $mode == isovalue
  set bones getstate normalizedIsoValue
  expect $bones > $skin
endif
screenshot "iso-bones.png"

savetestresults "iso.csv"
saveconversation "iso.zip"
