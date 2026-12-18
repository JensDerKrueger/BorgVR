# borgvr.gsccommands
# Uses the configured assistant profiles. Overwrites matching files below AgentTests.
opendataset 368AF4AC-CD8F-46B5-8C94-1D771EA3FE25
setdir AgentTests
setspeech false
setprompttimeout 300
clearcontext
reset
rendermode iso
isovalueNormalized 0.30
waitloaded

test "Look inside the skull"
aprompt "Leg mal eine Clip-Ebene durch den Schädel, so dass ich reinschauen kann."
set answer waitprompt 240
set status promptstatus
expect $status == completed
set clipped promptused set_clipping
expect $clipped == true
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

savetestresults "clipping.csv"
saveconversation "clipping.zip"
