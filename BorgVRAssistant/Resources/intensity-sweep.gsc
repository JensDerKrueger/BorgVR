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
      set ready 0
      if $elapsed >= $delay
        set ready 1
      endif
      if $step == $steps
        set ready 1
      endif
      if $ready
        set crossing $crossed * 1.0 / $steps
        set opaque $threshold + $width
        emit preview $image channel $channel threshold $threshold opaque_from $opaque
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
  set completed $step + 1
  progress $completed $total
  if $count >= $limit
    break
  endif
endrepeat

if $count == 0
  set opaque $fallbackLow + $width
  emit preview $fallback channel $channel threshold $fallbackLow opaque_from $opaque
endif
restoretf
emit field mode smoothstep
if $count == 0
  emit field significant_change false
else
  emit field significant_change true
endif

publish "The live renderer used a temporary smooth RGBA ramp. Each changed_fraction compares the selected frame with the reference frame relative to visible content. This is not a material label or a segmentation."

if $model
  set series "These images are part of one sweep series of the same dataset, at the same pose, framing, and scale. Only the transfer function varies. The series is ordered by the lower intensity threshold, from low to high. Compare visible features at corresponding image positions across the supplied images."
  set context "If a previous_preview description is provided, use it as context for what was visible just before this batch. A small bright fragment may be identifiable by its position in a larger structure visible in a different preview. Qualify uncertain matches; do not infer identity from intensity alone or report structures that are not visible in the image being described."
  set detail "Describe each image in one or two short sentences, even if it is empty or similar to another image. Name visible structures and where fragments occur; distinguish surfaces from internal structures. Do not rank or select a preview or propose edits."
  describe 5 "$series $context $detail"

  set target "For a specific target, select a preview only if its description gives positive evidence of that structure. If none does, return null for both preview_id and rgb. Do not substitute unrelated detail or infer a match from intensity alone."
  set quality "Only for a general request without a named target, select the most informative preview. Prefer coherent structures with distinct boundaries over a uniform mass or scattered fragments."
  set color "Ignore the existing preview color when the request specifies a new color. Use the requested normalized RGB or white [1,1,1] if no color is specified. Use null rgb with a selected ID only for an explicit unchanged copy. Return null for both fields only if no preview fits, no TF change is requested, or applying a preview would overwrite settings the user wants preserved in a partial edit."
  set fallback "Set allow_fallback true only when a specific requested structure was not found and the user allows trying other settings and viewpoints. Otherwise set it false."
  set choice select "$fallback $target $quality $color"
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
