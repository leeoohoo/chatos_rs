// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

pub(super) fn validate_parallel_write_ownership(
    tasks: &[LocalTaskSpec],
    dependencies: &[LocalTaskDependency],
) -> Result<(), String> {
    let mut write_scopes = Vec::new();
    for task in tasks {
        if let Some(owned_paths) = local_task_write_scope(&task.input, &task.task_id)? {
            write_scopes.push((task.task_id.as_str(), owned_paths));
        }
    }
    if write_scopes.len() < 2 {
        return Ok(());
    }

    let mut outgoing: HashMap<&str, Vec<&str>> = HashMap::new();
    for dependency in dependencies {
        outgoing
            .entry(dependency.prerequisite_task_id.as_str())
            .or_default()
            .push(dependency.task_id.as_str());
    }
    for left_index in 0..write_scopes.len() {
        for right_index in (left_index + 1)..write_scopes.len() {
            let (left_id, left_paths) = &write_scopes[left_index];
            let (right_id, right_paths) = &write_scopes[right_index];
            if task_reaches(left_id, right_id, &outgoing)
                || task_reaches(right_id, left_id, &outgoing)
            {
                continue;
            }
            if let Some(conflict) = local_task_write_scope_overlap(left_paths, right_paths) {
                return Err(format!(
                    "parallel write tasks have overlapping owned_paths: {left_id} and {right_id} conflict at {conflict}; declare disjoint paths or add a prerequisite"
                ));
            }
        }
    }
    Ok(())
}

fn task_reaches(start: &str, target: &str, outgoing: &HashMap<&str, Vec<&str>>) -> bool {
    let mut pending = VecDeque::from([start]);
    let mut visited = HashSet::new();
    while let Some(task_id) = pending.pop_front() {
        if !visited.insert(task_id) {
            continue;
        }
        for next in outgoing.get(task_id).into_iter().flatten() {
            if *next == target {
                return true;
            }
            pending.push_back(next);
        }
    }
    false
}

pub(super) fn validate_dependencies(
    task_ids: &HashSet<&str>,
    dependencies: &[LocalTaskDependency],
) -> Result<(), String> {
    let mut unique = HashSet::new();
    let mut indegree = task_ids
        .iter()
        .map(|task_id| ((*task_id).to_string(), 0_usize))
        .collect::<HashMap<_, _>>();
    let mut outgoing: HashMap<&str, Vec<&str>> = HashMap::new();
    for dependency in dependencies {
        validate_identifier("dependency.task_id", &dependency.task_id)?;
        validate_identifier(
            "dependency.prerequisite_task_id",
            &dependency.prerequisite_task_id,
        )?;
        if !task_ids.contains(dependency.task_id.as_str())
            || !task_ids.contains(dependency.prerequisite_task_id.as_str())
        {
            return Err("every dependency must reference tasks in the same graph".to_string());
        }
        if dependency.task_id == dependency.prerequisite_task_id {
            return Err("a task cannot depend on itself".to_string());
        }
        if !unique.insert((
            dependency.task_id.as_str(),
            dependency.prerequisite_task_id.as_str(),
        )) {
            return Err("task dependency is duplicated".to_string());
        }
        *indegree
            .get_mut(dependency.task_id.as_str())
            .expect("validated task") += 1;
        outgoing
            .entry(dependency.prerequisite_task_id.as_str())
            .or_default()
            .push(dependency.task_id.as_str());
    }
    let mut ready = indegree
        .iter()
        .filter_map(|(task_id, degree)| (*degree == 0).then_some(task_id.clone()))
        .collect::<VecDeque<_>>();
    let mut visited = 0;
    while let Some(task_id) = ready.pop_front() {
        visited += 1;
        for dependent in outgoing.get(task_id.as_str()).into_iter().flatten() {
            let degree = indegree.get_mut(*dependent).expect("validated dependent");
            *degree -= 1;
            if *degree == 0 {
                ready.push_back((*dependent).to_string());
            }
        }
    }
    if visited != task_ids.len() {
        return Err("task dependency graph contains a cycle".to_string());
    }
    Ok(())
}
