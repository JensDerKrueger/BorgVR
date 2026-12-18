# borgvr.gsccommands
# Uses the configured assistant profiles. Overwrites matching files below AgentTests.
opendataset 368AF4AC-CD8F-46B5-8C94-1D771EA3FE25
setdir AgentTests
setspeech false
setprompttimeout 300
clearcontext
reset
# Pose and clipping from the original cross-section run.
rendermode lighting
setrotationquaternion 0.0516908 0.82114583 -0.56486285 0.06306872
setscale 1.2393365
settranslation 0 -0.34
clip 0 1 0.5 1 0 1
waitloaded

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

savetestresults "section.csv"
saveconversation "section.zip"
