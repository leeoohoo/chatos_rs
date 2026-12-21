// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

import { render, screen } from '@testing-library/react';
import { Suspense } from 'react';
import { MemoryRouter, Route, Routes } from 'react-router-dom';
import { describe, expect, it, vi } from 'vitest';
import UserServiceModuleRoutes from './ModuleRoutes';

vi.mock('./pages/UsersPage', () => ({ UsersPage: () => <div>account-list</div> }));

describe('user administration', () => {
  it.each(['/users', '/users/models'])('opens accounts for %s', async (path) => {
    render(
      <MemoryRouter initialEntries={[path]}>
        <Suspense fallback={null}>
          <Routes>
            <Route path="/users/*" element={<UserServiceModuleRoutes />} />
          </Routes>
        </Suspense>
      </MemoryRouter>,
    );
    expect(await screen.findByText('account-list')).toBeTruthy();
  });
});
