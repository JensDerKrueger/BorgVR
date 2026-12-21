# borgvr.gsccommands
opendataset 48FB2162-FE7E-4C0E-B356-FFB142234A68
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
isovalueNormalized 0.27
setrotationquaternion 0 0 0 1
setscale 1.25
settranslation 0 0
waitloaded
screenshot "engine-start.png"

test "Parallel projection"
prompt "Schalte auf Parallelprojektion um und blende die Bounding Box ein."
set status promptstatus
expect $status == completed
set parallel getstate renderingOptions.parallelProjection
set box getstate renderingOptions.datasetBoundingBoxVisible
expect $parallel == true
expect $box == true
screenshot "engine-1.png"

test "Axial section"
prompt "Setze die obere Z-Clipgrenze auf 0,5 und lasse alle anderen Clipgrenzen unverändert."
set status promptstatus
expect $status == completed
repeat 3 as axis
  set lo getstate "clipMinimum.${axis}"
  set hi getstate "clipMaximum.${axis}"
  expect $lo == 0
  if $axis == 2
    expect $hi == 0.5
  else
    expect $hi == 1
  endif
endrepeat
screenshot "engine-2.png"

test "Restore projection"
prompt "Wechsle wieder zur perspektivischen Projektion und blende die Box aus. Behalte den Schnitt bei."
set status promptstatus
expect $status == completed
set parallel getstate renderingOptions.parallelProjection
set box getstate renderingOptions.datasetBoundingBoxVisible
expect $parallel == false
expect $box == false
set cut getstate clipMaximum.2
expect $cut == 0.5
screenshot "engine-3.png"

setparallelprojection $prevParallel
setfieldofview $prevFov
showboundingbox $prevBox
setbackgroundstate "$prevBackground"

savetestresults "engine.csv"
saveconversation "engine.zip"
