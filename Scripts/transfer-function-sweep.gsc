# borgvr.gsccommands
#
# Run on an open scalar dataset in TF rendering mode. Sweep is created next to
# a local .data file, or in the configured data folder for a built-in dataset.
# Matching filenames are overwritten.
# If interrupted, load Sweep/original-channel0.tf1d to restore the saved TF.

set channel 0
set width 0.06
set maxWidth 512

setdir Sweep
set original gettransferfunction $channel
savetf $channel "original-channel${channel}.tf1d"

repeat 101 as step
  set name "sweep-${step}"
  if $step < 100
    set name "sweep-0${step}"
    if $step < 10
      set name "sweep-00${step}"
    endif
  endif

  set threshold $step / 100.0
  smoothstep $channel $threshold $width
  set image capture $maxWidth
  savecapture $image "${name}.png"
  set completed $step + 1
  progress $completed 101
endrepeat

settransferfunction $channel "$original"
log "Saved sweep-000.png through sweep-100.png and restored the original transfer function."
