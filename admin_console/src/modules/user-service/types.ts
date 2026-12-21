// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

export type UserRole = 'super_admin' | 'user';
export type PrincipalType = 'human_user' | 'agent_account';

export interface AuthUser {
  id: string;
  username: string;
  display_name: string;
  role: UserRole;
  principal_type: PrincipalType;
}

export interface LoginPayload {
  username: string;
  password: string;
}

export interface LoginResponse {
  token: string;
  user: AuthUser;
}

export interface CurrentUserResponse {
  user: AuthUser;
}

export interface UserSummaryRecord {
  id: string;
  username: string;
  display_name: string;
  role: UserRole;
  enabled: boolean;
  created_at: string;
  updated_at: string;
  last_login_at?: string | null;
  agent_count: number;
  harness_provisioning?: HarnessProvisioningSummaryRecord | null;
}

export interface UserSummaryPageResponse {
  items: UserSummaryRecord[];
  total: number;
}

export interface UserOptionRecord {
  id: string;
  username: string;
  display_name: string;
}

export interface UserOptionPageResponse {
  items: UserOptionRecord[];
  total: number;
}

export interface InviteCodeRecord {
  id: string;
  label?: string | null;
  created_by_user_id: string;
  max_uses: number;
  used_count: number;
  expires_at_unix?: number | null;
  revoked_at?: string | null;
  last_used_at?: string | null;
  created_at: string;
  updated_at: string;
}

export interface CreateInviteCodePayload {
  label?: string;
  max_uses?: number;
  expires_in_days?: number;
}

export interface CreateInviteCodeResponse {
  code: string;
  invite: InviteCodeRecord;
}

export interface HarnessProvisioningSummaryRecord {
  status: 'pending' | 'provisioned' | 'failed' | string;
  harness_uid: string;
  harness_email: string;
  space_identifier: string;
  attempts: number;
  last_error?: string | null;
  last_attempt_at?: string | null;
  provisioned_at?: string | null;
  updated_at: string;
}

export interface CreateUserPayload {
  username: string;
  display_name?: string;
  password: string;
  role?: UserRole;
  enabled?: boolean;
}

export interface UpdateUserPayload {
  display_name?: string;
  role?: UserRole;
  enabled?: boolean;
}

export interface ChangePasswordPayload {
  current_password: string;
  new_password: string;
}

export interface ResetUserPasswordPayload {
  password: string;
}

export interface ProvisionHarnessPayload {
  password: string;
}

export interface AgentAccountListItem {
  id: string;
  username: string;
  display_name: string;
  owner_user_id: string;
  owner_username: string;
  owner_display_name: string;
  enabled: boolean;
  created_at: string;
  updated_at: string;
  last_login_at?: string | null;
}

export interface CreateAgentAccountPayload {
  username: string;
  display_name?: string;
  password: string;
  owner_user_id?: string;
  enabled?: boolean;
}

export interface UpdateAgentAccountPayload {
  display_name?: string;
  owner_user_id?: string;
  enabled?: boolean;
}

export interface ResetAgentPasswordPayload {
  password: string;
}

export interface HealthResponse {
  status: string;
  service: string;
  now: string;
}

export interface SystemConfigResponse {
  service: string;
  issuer: string;
  user_service_audience: string;
  database: {
    kind: string;
    configured: boolean;
  };
  user_access_ttl_seconds: number;
}
