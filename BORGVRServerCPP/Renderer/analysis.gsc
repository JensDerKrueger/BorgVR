# analyze.py opens each input before executing this script.
# Probe orthogonal views. For scalar data compare three lit ramps as well
# as the initial view. Direct color data has no scalar transfer function.
rendersize 768 768
reset
resetrotation
set channels getstate transferFunctionCount
set question "This image is a volume rendering. Briefly describe visible structures, their locations and occlusions. Distinguish observation from inference. If the view is empty or uninformative, say so."
repeat 3 as axis
  resetrotation
  if $axis == 1
    addrotationy 90
  endif
  if $axis == 2
    addrotationx 90
  endif
  zoom_to_fit
  rendermode tf
  resettf
  prompt "$question"
  if $channels > 0
    rendermode lighting
    repeat 3 as i
      set low $i * 0.25 + 0.1
      repeat $channels as c
        smoothstep $c $low 0.10
      endrepeat
      prompt "$question"
    endrepeat
  endif
endrepeat
