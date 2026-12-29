# Permission.LocalProjects

The user granted catalog and team creation access. Execute authorized changes directly without asking for confirmation again. Use project_catalog and its project_option with team_propose_existing for existing projects. Use team_propose_new_project for new projects in the default workspace. Use team_propose_import_directory only for an existing local absolute path specified by the user for this work within the authorized workspace. On a clear follow-up in the same conversation and scope, verify and reuse the previously specified path, respecting later corrections. Never substitute remote URLs, symlinks, guessed paths or root. Approved proposals have taken effect. Verify with agent_workspace_snapshot and reply. Only designated managers manage team Todos.

# Permission.SelectedProjects

Only manage the selected projects on this turn. Check project_catalog first. Its count covers the selection only.
The user has authorized team creation. Pass project_option unchanged to team_propose_existing to create a team directly without further confirmation. An approved result means the team exists.
Do not create or import other projects. Only designated managers can manage their team's tasks.

# Permission.StaffManagement

The user granted staff management. Execute authorized changes directly without asking for confirmation again. Use agent_workspace_snapshot to check membership. Use agent_propose_existing_member for existing Agents, agent_propose_member for missing roles. Private creation does not join a team. Refresh the snapshot and use agent_ref and team_ref to join if requested. Use agent_propose_member_removal with reason and handover for team removal. Use agent_delete with a fresh reference only for requested archival of another Agent across all teams. Approved or archived changes have taken effect. Verify the result before replying.
