-- SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
-- Required Notice: Copyright (c) 2025 AI Chat Team

-- A locked per-account row allocates commit-ordered contiguous cursors.
-- Identity columns contain public verification keys only.
CREATE TABLE device_sync_vaults(
    owner_id TEXT NOT NULL, source_id TEXT NOT NULL, vault TEXT NOT NULL,
    head BIGINT NOT NULL DEFAULT 0 CHECK (head >= 0),
    PRIMARY KEY (owner_id, source_id)
);
CREATE TABLE device_sync_members(
    owner_id TEXT NOT NULL, source_id TEXT NOT NULL, device TEXT NOT NULL,
    revoked BOOLEAN NOT NULL DEFAULT FALSE,
    acknowledged BIGINT NOT NULL DEFAULT 0 CHECK (acknowledged >= 0),
    PRIMARY KEY(owner_id,source_id,device),
    FOREIGN KEY(owner_id,source_id) REFERENCES device_sync_vaults ON DELETE CASCADE
);
CREATE TABLE device_sync_events(
    owner_id TEXT NOT NULL, source_id TEXT NOT NULL,
    seq BIGINT NOT NULL CHECK (seq > 0), op UUID NOT NULL,
    nonce BYTEA NOT NULL CHECK (octet_length(nonce) = 12),
    ciphertext BYTEA NOT NULL CHECK (octet_length(ciphertext) BETWEEN 16 AND 8388624),
    PRIMARY KEY(owner_id,source_id,seq),
    UNIQUE(owner_id,source_id,op),
    FOREIGN KEY(owner_id,source_id) REFERENCES device_sync_vaults ON DELETE CASCADE
);
