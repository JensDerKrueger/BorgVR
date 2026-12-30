# borgvr.gsccommands
# Check the renderer and the actual offscreen rendering path.
vkinfo
set gpu vkinfo device
repeat 2 as i
  set pass $i + 1
  log "Pass $pass on $gpu"
  vktest
endrepeat
