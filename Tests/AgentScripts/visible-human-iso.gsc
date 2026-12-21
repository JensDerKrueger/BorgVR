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
rendermode iso
isovalueNormalized 0.38
setrotationquaternion 0 0.70710678 -0.70710678 0
setscale 1.48
settranslation 0 0
waitloaded
screenshot "iso-start.png"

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

setparallelprojection $prevParallel
setfieldofview $prevFov
showboundingbox $prevBox
setbackgroundstate "$prevBackground"

savetestresults "iso.csv"
saveconversation "iso.zip"
