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
smoothstep 0 0.12 0.12
setrotationquaternion 0 0.70710678 -0.70710678 0
setscale 1.48
settranslation 0 0
clip 0 1 0.5 1 0 1
waitloaded
screenshot "section-start.png"

test "Contrast on the cut plane"
prompt "Wähle mithilfe eines TF-Sweeps eine Darstellung, bei der ich möglichst viele Details auf der Schnittfläche erkennen kann."
set status promptstatus
expect $status == completed
set mode getstate renderMode
expect $mode == transfer_function
set cut getstate clipMinimum.1
expect $cut == 0.5
screenshot "section.png"
savetf 0 "section.tf1d"

test "Lung surface on the same cut"
prompt "Wähle mit einem 1D-TF-Sweep eine Darstellung, in der ich die räumliche Oberfläche der Lunge gut erkennen kann. Behalte den Schnitt bei."
set status promptstatus
expect $status == completed
set mode getstate renderMode
expect $mode == transfer_function_lighting
set cut getstate clipMinimum.1
expect $cut == 0.5
screenshot "lung.png"
savetf 0 "lung.tf1d"

setparallelprojection $prevParallel
setfieldofview $prevFov
showboundingbox $prevBox
setbackgroundstate "$prevBackground"

savetestresults "section.csv"
saveconversation "section.zip"
