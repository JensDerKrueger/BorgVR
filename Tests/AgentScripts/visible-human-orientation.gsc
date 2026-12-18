# borgvr.gsccommands
# Uses the configured assistant profiles. Overwrites matching files below AgentTests.
opendataset 368AF4AC-CD8F-46B5-8C94-1D771EA3FE25
setdir AgentTests
setspeech false
setprompttimeout 300
clearcontext
set prevParallel getstate renderingOptions.parallelProjection
set prevFov getstate renderingOptions.screenFieldOfViewDegrees
set prevBox getstate renderingOptions.datasetBoundingBoxVisible
reset
setparallelprojection false
setfieldofview 45
showboundingbox false
rendermode lighting
smoothstep 0 0.10 0.06
setrotationquaternion -0.27059805 0.65328148 -0.65328148 -0.27059805
setscale 1.48
settranslation 0 0
waitloaded
screenshot "orientation-start.png"

test "Bones and front view"
set initial getstate transform.rotation
prompt "Ändere die TF so dass die Knochen sichtbar werden und drehe den Datensatz so dass ich von vorne auf ihn schaue."
set status promptstatus
expect $status == completed
set front getstate transform.rotation
expect $front != $initial
screenshot "front.png"

test "Top view"
prompt "Drehe den Datensatz so dass ich von oben auf ihn schaue."
set status promptstatus
expect $status == completed
set top getstate transform.rotation
expect $top != $front
screenshot "top.png"

setparallelprojection $prevParallel
setfieldofview $prevFov
showboundingbox $prevBox

savetestresults "orientation.csv"
saveconversation "orientation.zip"
