# Compare visual directions

Translate the brief into a test a viewer can perform. For instance, in a strongly immersive product the arrival should feel like crossing a threshold. Reading may become quiet without weakening the arrival. In an analytical workspace the main anomaly should be discoverable at a glance.

Decide where visual quality comes from. If the design depends on art, obtain or produce the key art first. If typography carries it, test actual copy and fonts at the target width. Keep product UI and text editable. Exclude internal review notes, technical claims and demo labels from product surfaces unless required.

For an exploratory draft:

1. Pick one representative screen. Hold the task and content constant while changing the focal object, viewpoint, negative space, hierarchy or interaction. A palette swap is insufficient. Make the alternatives comparable at the same viewport. Do not implement the other screens in shared scripts yet.
2. Build the first screen, open its preview, inspect the actual image and call `save_direction` with a short name and what the viewer notices first. Replace that same HTML entry and supporting files or replace the same SVG board for the next idea. Each snapshot preserves its own files. The comparison image is the initial frame of the most recently opened viewport for that revision. Finish each with the same viewport. If the Host cannot save comparison images and the user wants a choice, show the returned previews in chat when available or use separate single-concept drafts so each remains viewable. Compare at least two. Use `replace: true` only to revise a named temporary alternative.
3. Choose based on what the user values, including legibility and feasibility. If the user requested a choice, leave alternatives in **设计结果** and wait. They can click **选用此方案** or name a direction in chat. On resumption, reselect the draft by title to read its current state. Honor an existing choice. For a pending choice in chat or when the user left the decision to you, call `choose_direction` with the exact name and a specific reason. Selection restores the winner and releases the other temporary sources. Comparison images on supported Hosts and notes remain available.
4. Recheck the chosen screen at its intended sizes. Improve the weakest part before expanding.

For a multi-scene experience, define a distinct shot and action for each place. A wide establishing view may suit an entrance. A close-up over water with a reachable object may suit retrieving a message. Share materials, lighting logic and type while moving the camera and changing the interaction. For a utilitarian app, keep navigation predictable and vary the working area where the task changes.
