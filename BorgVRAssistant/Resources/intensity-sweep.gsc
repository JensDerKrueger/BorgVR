# Inputs: channel, model (vision selection available).
storetf
if $can_transfer_function_lighting
  rendermode transfer_function_lighting
else
  if $can_transfer_function
    rendermode transfer_function
  endif
endif
set width 0.06
set wideWidth 0.20
set paired $can_transfer_function_lighting * $can_transfer_function
set cutoff 0.2
set palette grayscale
set steps 100
set total $steps + 1
set delay 4
set limit 10
set size 512
set count 0
set crossed -1
set best -1

repeat $total as step
  set ready 0
  set threshold $step * 1.0 / $steps
  smoothstep $channel $threshold $width $palette
  if $step == 0
    set reference capture $size
    set referenceLow $threshold
    set fallback $reference
    set fallbackLow $threshold
  else
    set image capture $size $reference
    set change difference $reference $image
    if $change < $cutoff
      set crossed -1
      if $count == 0
        if $change > $best
          set best $change
          set fallback $image
          set fallbackLow $threshold
        endif
      endif
    else
      if $crossed < 0
        set crossed $step
      endif
      set elapsed $step - $crossed
      if $elapsed >= $delay
        set ready 1
      endif
      if $step == $steps
        set ready 1
      endif
      if $ready
        set crossing $crossed * 1.0 / $steps
        emit row transitions reference_threshold $referenceLow crossed_threshold $crossing changed_fraction $change candidate_id $image candidate_threshold $threshold delay_steps $elapsed
        emit finding candidate_thresholds $threshold
        set referenceLow $threshold
        set reference $image
        set crossed -1
        set count $count + 1
        unset fallback
      endif
    endif
  endif
  if $step == $steps
    if $count == 0
      set reference $fallback
      set referenceLow $fallbackLow
      set ready 1
    endif
  endif
  if $ready
    set opaque $referenceLow + $width
    emit preview $reference channel $channel threshold $referenceLow opaque_from $opaque lighting $can_transfer_function_lighting
    if $paired
      # Keep the midpoint fixed, narrowing the second ramp near intensity zero.
      set center $width / 2 + $referenceLow
      set halfWidth $wideWidth / 2
      if $halfWidth > $center
        set halfWidth $center
      endif
      set low $center - $halfWidth
      set span $halfWidth * 2
      set high $center + $halfWidth
      rendermode transfer_function
      smoothstep $channel $low $span $palette
      set alternate capture $size
      emit preview $alternate channel $channel threshold $low opaque_from $high lighting 0 paired_with $reference
      # Only the original series participates in transition detection.
      rendermode transfer_function_lighting
    endif
  endif
  set completed $step + 1
  progress $completed $total
  if $count >= $limit
    break
  endif
endrepeat

restoretf
emit field mode smoothstep
if $count == 0
  emit field significant_change false
else
  emit field significant_change true
endif

publish "Each changed_fraction compares a candidate with its reference in the original smooth RGBA series. A paired_with image is an unlit alternative at the same ramp midpoint, not a separate transition."

if $model
  set series "Same dataset, pose, framing and scale throughout. Compare corresponding regions as intensity increases."
  set batch 5
  if $paired
    set batch 4
    set series "$series Images come in consecutive pairs at the same intensity midpoint: first a steep lit ramp, then a gradual unlit ramp. Compare surface relief and intensity detail on cut planes. Describe each image separately, in order."
  endif
  set context "If a previous_preview description is provided, use it as context for what was visible just before this batch. A small bright fragment may be identifiable by its position in a larger structure visible in a different preview. Qualify uncertain matches; do not infer identity from intensity alone or report structures that are not visible in the image being described."
  set detail "Describe each image separately in 1-2 sentences. Name visible structures and fragment locations. On cut planes, report lost detail in uniform white or black tissue, ignoring background. Do not rank or select."
  describe $batch "$series $context $detail"

  set target "For a named target, require visible evidence in the description, not intensity alone or unrelated detail."
  set quality "Without a named target, favor coherent detail across the requested region, not isolated contrast or large featureless areas."
  if $paired
    set quality "$quality Compare both descriptions in each consecutive pair. If both fit, prefer the first (lit) for 3D shape, the second (unlit) for cut-plane intensity detail."
  endif
  set color "Use the requested normalized rgb regardless of preview color, or white [1,1,1] by default. Use null rgb with an ID only for an explicit unchanged copy. Return null preview_id and rgb if no preview fits, no TF change is requested or applying one would overwrite settings the user wants preserved."
  set fallback "Set allow_fallback true only if a named target was not found and the user allows other settings and viewpoints; otherwise false."
  set choice select "$fallback $target $quality $color"
  # Refine only a selected unlit ramp. Do not apply the intermediate choice.
  set optimize 0
  if $choice == colored
    set optimize 1
  endif
  if $choice == original
    set optimize 1
  endif
  if $optimize
    set lit selected lighting
    if $lit == 0
      set start selected threshold
      set sourceID selected id
      refine
      storetf
      rendermode transfer_function
      repeat 4 as index
        set tenths $index + 2
        set span $tenths / 10.0
        set high $start + $span
        smoothstep $channel $start $span $palette
        set variant capture $size
        emit preview $variant channel $channel threshold $start width $span opaque_from $high lighting 0 refined_from $sourceID
        set completed $index + 1
        progress $completed 4
      endrepeat
      restoretf
      publish "Unlit RGBA variants of $sourceID share a fixed ramp start at $start. Only the width changes. These are not new intensity transitions."
      describe 4 "Same unlit volume, pose and clipping in all four images. The RGBA ramp starts at the same intensity and widens in order: 0.20, 0.30, 0.40, 0.50. Compare corresponding regions for distinguishable intensity levels and boundaries. $detail"
      set contrast "For cut-plane detail, prefer a broad range of distinguishable intensities across the entire requested region. Avoid large uniform white or black areas that hide detail. Ignore background. Prefer a wider ramp if it restores detail without losing the target."
      set choice select "$target $contrast Choose one of these four variants. Return null preview_id to keep the previous choice if no variant fits or an exact copy was requested. The original color is preserved: return null rgb and set allow_fallback false."
    endif
  endif
  emit field selection $choice
  if $choice == colored
    apply_colored_preview
  else
    if $choice == original
      apply_preview
    else
      emit note "No sweep preview was selected for the request."
    endif
  endif
endif
