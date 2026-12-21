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
setscale 2.7
settranslation 0 -0.65
waitloaded
screenshot "clipping-start.png"

test "Look inside the skull"
aprompt "Leg mal eine Clip-Ebene durch den Schädel, so dass ich reinschauen kann."
set answer waitprompt 240
set status promptstatus
expect $status == completed
set clipped promptused set_clipping
expect $clipped == true
set near getstate clipMinimum.1
set far getstate clipMaximum.1
set front viewangle 0 -1 0
if $front <= 15
  expect $near > 0
  expect $far == 1
endif
screenshot "skull.png"

test "Reset clipping"
prompt "Setze das Clipping vollständig zurück."
set status promptstatus
expect $status == completed
repeat 3 as axis
  set lo getstate "clipMinimum.${axis}"
  set hi getstate "clipMaximum.${axis}"
  expect $lo == 0
  expect $hi == 1
endrepeat
screenshot "unclipped.png"

setparallelprojection $prevParallel
setfieldofview $prevFov
showboundingbox $prevBox
setbackgroundstate "$prevBackground"

savetestresults "clipping.csv"
saveconversation "clipping.zip"
