# borgvr.gsccommands
# Uses the configured assistant profiles. Each batch has its own output directory.
opendataset 368AF4AC-CD8F-46B5-8C94-1D771EA3FE25
setdir AgentTests/$runID
setspeech false
setprompttimeout 300
setfactcache off
clearcontext
set prevParallel getstate renderingOptions.parallelProjection
set prevFov getstate renderingOptions.screenFieldOfViewDegrees
set prevBox getstate renderingOptions.datasetBoundingBoxVisible
set prevBackground getbackground
reset
background gradient 0.05 0.05 0.08 0.05 0.05 0.08
background solid
setparallelprojection false
setfieldofview 45
showboundingbox false
rendermode tf
smoothstep 0 0.30 0.09
setrotationquaternion 0 0.70710678 -0.70710678 0
setscale 1.48
settranslation 0 0
waitloaded
screenshot "sequence-start.png"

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

setparallelprojection $prevParallel
setfieldofview $prevFov
showboundingbox $prevBox
setbackgroundstate "$prevBackground"

savetestresults "sequence.csv"
saveconversation "sequence.zip"
