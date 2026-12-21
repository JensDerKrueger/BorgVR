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
rendermode lighting
smoothstep 0 0.10 0.06
setrotationquaternion -0.27059805 0.65328148 -0.65328148 -0.27059805
setscale 1.48
settranslation 0 0
waitloaded
screenshot "orientation-start.png"

test "Bones and front view"
prompt "Ändere die TF so dass die Knochen sichtbar werden und drehe den Datensatz so dass ich von vorne auf ihn schaue."
set status promptstatus
expect $status == completed
# Visible Human: front is -Y, crown is -Z in dataset coordinates.
set front viewangle 0 -1 0
expect $front <= 15
screenshot "front.png"

test "Top view"
prompt "Drehe den Datensatz so dass ich von oben auf ihn schaue."
set status promptstatus
expect $status == completed
set top viewangle 0 0 -1
expect $top <= 15
screenshot "top.png"

setparallelprojection $prevParallel
setfieldofview $prevFov
showboundingbox $prevBox
setbackgroundstate "$prevBackground"

savetestresults "orientation.csv"
saveconversation "orientation.zip"
