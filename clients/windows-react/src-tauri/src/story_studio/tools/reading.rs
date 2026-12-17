use super::*;

pub(super) fn read_assets(
    arguments: &str,
    run: &StoryPlanningRun,
) -> Result<StoryAgentToolOutcome, String> {
    let arguments: PageArguments = decode(arguments)?;
    let resources = resource_summaries(&run.draft);
    if arguments.offset > resources.len() || !(1..=50).contains(&arguments.limit) {
        return Err(forbidden_target());
    }
    let items = resources
        .into_iter()
        .skip(arguments.offset)
        .take(arguments.limit)
        .collect::<Vec<_>>();
    let next = arguments.offset.saturating_add(items.len());
    json_outcome(
        json!({
            "offset": arguments.offset,
            "nextOffset": (next < run.draft.characters.len() + run.draft.scenes.len() + run.draft.props.len()).then_some(next),
            "items": items
        }),
        true,
    )
}

pub(super) fn read_segments(
    arguments: &str,
    run: &StoryPlanningRun,
) -> Result<StoryAgentToolOutcome, String> {
    let arguments: PageArguments = decode(arguments)?;
    if arguments.offset > run.draft.segments.len() || !(1..=50).contains(&arguments.limit) {
        return Err(forbidden_target());
    }
    let items = run
        .draft
        .segments
        .iter()
        .skip(arguments.offset)
        .take(arguments.limit)
        .map(|segment| {
            json!({
                "id": segment.id,
                "title": segment.title,
                "synopsis": clipped(&segment.synopsis, 250),
                "kind": segment_kind(segment.kind),
                "seconds": segment.seconds,
                "sourceStart": segment.source_range.start,
                "sourceEnd": segment.source_range.end,
                "detailSaved": segment.detail.is_some()
            })
        })
        .collect::<Vec<_>>();
    let next = arguments.offset.saturating_add(items.len());
    json_outcome(
        json!({
            "offset": arguments.offset,
            "nextOffset": (next < run.draft.segments.len()).then_some(next),
            "items": items
        }),
        true,
    )
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct GraphArguments {
    pub(super) node_offset: usize,
    pub(super) edge_offset: usize,
    pub(super) limit: usize,
}

pub(super) fn read_graph(
    arguments: &str,
    run: &StoryPlanningRun,
) -> Result<StoryAgentToolOutcome, String> {
    let arguments: GraphArguments = decode(arguments)?;
    if arguments.node_offset > 400
        || arguments.edge_offset > 4_000
        || !(1..=50).contains(&arguments.limit)
    {
        return Err(forbidden_target());
    }
    let project = &run.draft;
    let mut nodes = vec![json!({
        "id": format!("project:{}", project.id),
        "entityID": project.id,
        "kind": "project",
        "name": project.title,
        "summary": clipped(&project.summary, 300),
        "hasWrittenProfile": !project.summary.is_empty(),
        "hasConfirmedImage": false,
        "hasVideo": false
    })];
    nodes.extend(project.characters.iter().map(|value| {
        graph_resource_node(
            "character",
            &value.id,
            &value.name,
            &value.image_prompt,
            value.media.confirmed_image_id.is_some(),
        )
    }));
    nodes.extend(project.scenes.iter().map(|value| {
        graph_resource_node(
            "scene",
            &value.id,
            &value.name,
            &value.image_prompt,
            value.media.confirmed_image_id.is_some(),
        )
    }));
    nodes.extend(project.props.iter().map(|value| {
        graph_resource_node(
            "prop",
            &value.id,
            &value.name,
            &value.image_prompt,
            value.media.confirmed_image_id.is_some(),
        )
    }));
    nodes.extend(project.segments.iter().map(|value| json!({
        "id": format!("segment:{}", value.id),
        "entityID": value.id,
        "kind": "segment",
        "name": value.title,
        "summary": format!("{} · {}s · {}", segment_kind(value.kind), value.seconds, clipped(&value.synopsis, 260)),
        "hasWrittenProfile": value.detail.is_some(),
        "hasConfirmedImage": value.first_frames.confirmed_image_id.is_some(),
        "hasVideo": value.video.is_some()
    })));
    let project_node = format!("project:{}", project.id);
    let mut edges = nodes
        .iter()
        .skip(1)
        .filter_map(|node| node.get("id").and_then(Value::as_str))
        .map(|id| {
            json!({
                "id": format!("contains:{id}"), "kind": "project_contains",
                "from": project_node, "to": id, "segmentID": null,
                "action": null, "position": null, "startSecond": null, "endSecond": null
            })
        })
        .collect::<Vec<_>>();
    for segment in &project.segments {
        for (kind, id) in segment
            .character_ids
            .iter()
            .map(|id| ("character", id))
            .chain(segment.scene_ids.iter().map(|id| ("scene", id)))
            .chain(segment.prop_ids.iter().map(|id| ("prop", id)))
        {
            edges.push(json!({
                "id": format!("reference:{}:{kind}:{id}", segment.id),
                "kind": "segment_references", "from": format!("segment:{}", segment.id),
                "to": format!("{kind}:{id}"), "segmentID": segment.id,
                "action": null, "position": null, "startSecond": null, "endSecond": null
            }));
        }
    }
    edges.extend(project.relations.iter().map(|value| {
        json!({
            "id": format!("appearance:{}", value.id), "kind": "character_in_scene",
            "from": format!("character:{}", value.character_id),
            "to": format!("scene:{}", value.scene_id), "segmentID": value.segment_id,
            "action": value.action, "position": value.position,
            "startSecond": value.start_second, "endSecond": value.end_second
        })
    }));
    let node_page = nodes
        .iter()
        .skip(arguments.node_offset)
        .take(arguments.limit)
        .cloned()
        .collect::<Vec<_>>();
    let edge_page = edges
        .iter()
        .skip(arguments.edge_offset)
        .take(arguments.limit)
        .cloned()
        .collect::<Vec<_>>();
    let next_node = arguments.node_offset.saturating_add(node_page.len());
    let next_edge = arguments.edge_offset.saturating_add(edge_page.len());
    json_outcome(
        json!({
            "nodeCount": nodes.len(), "edgeCount": edges.len(),
            "nodes": node_page, "edges": edge_page,
            "nextNodeOffset": (next_node < nodes.len()).then_some(next_node),
            "nextEdgeOffset": (next_edge < edges.len()).then_some(next_edge)
        }),
        true,
    )
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct SliceArguments {
    pub(super) offset: usize,
    pub(super) limit: usize,
}

pub(super) fn read_source(
    arguments: &str,
    run: &mut StoryPlanningRun,
) -> Result<StoryAgentToolOutcome, String> {
    let arguments: SliceArguments = decode(arguments)?;
    let length = char_count(&run.draft.source);
    if arguments.offset >= length
        || !(1..=1_200).contains(&arguments.limit)
        || (run.stage == StoryPlanningStage::Outline && arguments.offset > run.read_through)
    {
        return Err(incomplete_plan());
    }
    let part = char_slice(&run.draft.source, arguments.offset, arguments.limit);
    let next = arguments.offset.saturating_add(char_count(&part));
    let progressed = next > run.read_through;
    if arguments.offset <= run.read_through {
        run.read_through = run.read_through.max(next);
    }
    json_outcome(
        json!({"offset": arguments.offset, "nextOffset": next, "sourceLength": length, "text": part}),
        progressed,
    )
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct TextArguments {
    pub(super) field: String,
    pub(super) offset: usize,
    pub(super) limit: usize,
}

pub(super) fn read_text(
    arguments: &str,
    run: &StoryPlanningRun,
) -> Result<StoryAgentToolOutcome, String> {
    let arguments: TextArguments = decode(arguments)?;
    let value = match arguments.field.as_str() {
        "description" => &run.draft.description,
        "style" => &run.draft.style,
        "summary" => &run.draft.summary,
        _ => return Err(forbidden_target()),
    };
    let length = char_count(value);
    if arguments.offset > length || !(1..=1_200).contains(&arguments.limit) {
        return Err(forbidden_target());
    }
    let part = char_slice(value, arguments.offset, arguments.limit);
    json_outcome(
        json!({
            "field": arguments.field, "offset": arguments.offset,
            "nextOffset": arguments.offset + char_count(&part), "length": length, "text": part
        }),
        true,
    )
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct AssetArguments {
    #[serde(rename = "assetID")]
    pub(super) asset_id: String,
}

pub(super) fn read_asset(
    arguments: &str,
    run: &StoryPlanningRun,
) -> Result<StoryAgentToolOutcome, String> {
    let arguments: AssetArguments = decode(arguments)?;
    let project = &run.draft;
    let value = if let Some(asset) = project
        .characters
        .iter()
        .find(|value| value.id == arguments.asset_id)
    {
        json!({
            "id": asset.id, "name": asset.name, "kind": "character",
            "characterProfile": asset.profile,
            "prompt": clipped(&asset.image_prompt, 500),
            "promptLength": char_count(&asset.image_prompt)
        })
    } else if let Some(asset) = project
        .scenes
        .iter()
        .find(|value| value.id == arguments.asset_id)
    {
        json!({
            "id": asset.id, "name": asset.name, "kind": "scene",
            "sceneProfile": asset.profile,
            "prompt": clipped(&asset.image_prompt, 500),
            "promptLength": char_count(&asset.image_prompt)
        })
    } else if let Some(asset) = project
        .props
        .iter()
        .find(|value| value.id == arguments.asset_id)
    {
        json!({
            "id": asset.id, "name": asset.name, "kind": "prop",
            "prompt": clipped(&asset.image_prompt, 500),
            "promptLength": char_count(&asset.image_prompt)
        })
    } else {
        return Err(forbidden_target());
    };
    json_outcome(value, true)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct AssetPromptArguments {
    #[serde(rename = "assetID")]
    pub(super) asset_id: String,
    pub(super) offset: usize,
    pub(super) limit: usize,
}

pub(super) fn read_asset_prompt(
    arguments: &str,
    run: &StoryPlanningRun,
) -> Result<StoryAgentToolOutcome, String> {
    let arguments: AssetPromptArguments = decode(arguments)?;
    let prompt = resource_prompt(&run.draft, &arguments.asset_id).ok_or_else(forbidden_target)?;
    let length = char_count(prompt);
    if arguments.offset > length || !(1..=1_200).contains(&arguments.limit) {
        return Err(forbidden_target());
    }
    let part = char_slice(prompt, arguments.offset, arguments.limit);
    json_outcome(
        json!({
            "assetID": arguments.asset_id, "offset": arguments.offset,
            "nextOffset": arguments.offset + char_count(&part), "length": length, "text": part
        }),
        true,
    )
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct SegmentArguments {
    #[serde(rename = "segmentID")]
    pub(super) segment_id: String,
}

pub(super) fn read_segment(
    arguments: &str,
    run: &StoryPlanningRun,
) -> Result<StoryAgentToolOutcome, String> {
    let arguments: SegmentArguments = decode(arguments)?;
    let index = run
        .draft
        .segments
        .iter()
        .position(|value| value.id == arguments.segment_id)
        .ok_or_else(forbidden_target)?;
    let segment = &run.draft.segments[index];
    let adjacent = json!({
        "current": segment_state(segment),
        "previous": index.checked_sub(1).map(|value| segment_state(&run.draft.segments[value])),
        "next": run.draft.segments.get(index + 1).map(segment_state)
    });
    let source_excerpt = if segment.kind == StorySegmentKind::Transition
        && segment.source_range.start == segment.source_range.end
    {
        format!(
            "（转场分段位于原文边界 {}，不额外消耗剧情原文。）",
            segment.source_range.start
        )
    } else if segment.source_range.end > segment.source_range.start
        && segment.source_range.end <= char_count(&run.draft.source)
    {
        char_slice(
            &run.draft.source,
            segment.source_range.start,
            segment.source_range.end - segment.source_range.start,
        )
    } else {
        return Err(incomplete_plan());
    };
    let relations = run
        .draft
        .relations
        .iter()
        .filter(|value| value.segment_id == segment.id)
        .collect::<Vec<_>>();
    json_outcome(
        json!({
            "id": segment.id, "title": segment.title, "synopsis": segment.synopsis,
            "kind": segment_kind(segment.kind), "seconds": segment.seconds,
            "characterIDs": segment.character_ids, "sceneIDs": segment.scene_ids,
            "propIDs": segment.prop_ids, "detailSaved": segment.detail.is_some(),
            "sourceStart": segment.source_range.start, "sourceEnd": segment.source_range.end,
            "sourceExcerpt": source_excerpt, "adjacentContinuity": adjacent,
            "relations": relations
        }),
        true,
    )
}
