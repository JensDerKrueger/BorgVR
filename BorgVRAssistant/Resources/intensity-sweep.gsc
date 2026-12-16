# Inputs: channel, palette, width and cutoff. The host scopes temporary TF
# changes and restores the original on completion, except on user takeover.
set steps 100
set total $steps + 1
set delay 4
set limit 10
set size 512
set count 0
set crossed -1
set best -1

repeat $total as step
  set threshold $step * 1.0 / $steps
  smoothstep $channel $threshold $width $palette
  if $step == 0
    set reference capture $size
    set fallback $reference
  else
    set image capture $size $reference
    set change difference $reference $image
    if $change < $cutoff
      set crossed -1
      if $count == 0
        if $change > $best
          set best $change
          set fallback $image
        endif
      endif
    else
      if $crossed < 0
        set crossed $step
      endif
      set elapsed $step - $crossed
      set ready 0
      if $elapsed >= $delay
        set ready 1
      endif
      if $step == $steps
        set ready 1
      endif
      if $ready
        set crossing $crossed * 1.0 / $steps
        emit preview $image $reference $crossing $elapsed $change
        set reference $image
        set crossed -1
        set count $count + 1
        unset fallback
      endif
    endif
  endif
  set completed $step + 1
  progress $completed $total
  if $count >= $limit
    break
  endif
endrepeat

if $count == 0
  emit preview $fallback
endif
