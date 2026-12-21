# borgvr.gsccommands
opendataset 867CC17C-50A1-4CCC-B602-1AFCA9176DCB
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
isovalueNormalized 0.08
setrotationquaternion 0 0 0 1
setscale 1.2
settranslation 0 0
waitloaded
screenshot "tomato-start.png"

test "Reveal chambers"
prompt "Schneide die Tomate mittig auf, sodass ihre Kammern erkennbar werden."
set status promptstatus
expect $status == completed
screenshot "tomato-1.png"

test "Follow-up"
set before0 getstate transform.scale.0
prompt "Zeige mir eine davon vergrößert."
set status promptstatus
expect $status == completed
set after0 getstate transform.scale.0
expect $after0 > $before0
screenshot "tomato-2.png"

test "Overview"
prompt "Zeige mir wieder die ganze Tomate von außen."
set status promptstatus
expect $status == completed
repeat 3 as axis
  set lo getstate "clipMinimum.${axis}"
  set hi getstate "clipMaximum.${axis}"
  expect $lo == 0
  expect $hi == 1
endrepeat
screenshot "tomato-3.png"

setparallelprojection $prevParallel
setfieldofview $prevFov
showboundingbox $prevBox
setbackgroundstate "$prevBackground"

savetestresults "tomato.csv"
saveconversation "tomato.zip"
