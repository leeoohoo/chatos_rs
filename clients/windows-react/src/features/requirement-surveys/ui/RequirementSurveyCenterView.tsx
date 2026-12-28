import { requirementDraft } from "../application/requirementNavigation";
import { reviewable } from "../domain/requirementInbox";
import { useEffect, useMemo, useState } from "react";
import { useRequirementSurveyCenterStore } from "../application/requirementSurveyCenterStore";
import { useRequirementSurveyFollowUpStore } from "../application/requirementSurveyFollowUpStore";
import {
  isRequirementSurveySubmissionValid,
  toggleRequirementSurveyChoice,
  type RequirementSurvey,
  type RequirementSurveyAnswers,
} from "../domain/requirementSurvey";
import type { RequirementSurveyPort } from "../ports/RequirementSurveyPort";
import "./requirementSurvey.css";

interface RequirementSurveyCenterViewProps {
  hostReady: boolean;
  ownerUserId: string;
  projects: Array<{ id: string; title: string }>;
  port: RequirementSurveyPort;
  onOpenConversation?(projectId: string, conversationId: string): void;
  onOpenTeam?(roomId: string, todoId: string): void;
}

export function RequirementSurveyCenterView({
  hostReady,
  ownerUserId,
  projects,
  port,
  onOpenConversation,
  onOpenTeam,
}: RequirementSurveyCenterViewProps) {
  const surveys = useRequirementSurveyCenterStore((state) => state.surveys);
  const isLoading = useRequirementSurveyCenterStore((state) => state.isLoading);
  const submittingSurveyIds = useRequirementSurveyCenterStore((state) => state.submittingSurveyIds);
  const error = useRequirementSurveyCenterStore((state) => state.error);
  const activate = useRequirementSurveyCenterStore((state) => state.activate);
  const refresh = useRequirementSurveyCenterStore((state) => state.refresh);
  const submit = useRequirementSurveyCenterStore((state) => state.submit);
  const reset = useRequirementSurveyCenterStore((state) => state.reset);
  const [selectedProjectId, setSelectedProjectId] = useState<string | null>(null);
  const [selectedSurveyId, setSelectedSurveyId] = useState<string | null>(null);
  const [projectPage, setProjectPage] = useState(0);
  const [projectPageSize, setProjectPageSize] = useState(20);
  const [surveyPage, setSurveyPage] = useState(0);
  const [surveyPageSize, setSurveyPageSize] = useState(20);
  const projectIdentity = useMemo(
    () => projects.map((project) => `${project.id}\u0000${project.title}`).join("\u0001"),
    [projects],
  );
  const selectedProject = projects.find((project) => project.id === selectedProjectId) ?? null;
  const selectedSurvey = surveys.find((survey) => survey.surveyId === selectedSurveyId) ?? null;
  const selectedProjectSurveys = selectedProject
    ? surveys.filter((survey) => survey.projectId === selectedProject.id)
    : [];
  const projectPageCount = Math.max(1, Math.ceil(projects.length / projectPageSize));
  const surveyPageCount = Math.max(1, Math.ceil(selectedProjectSurveys.length / surveyPageSize));
  const visibleProjects = projects.slice(
    projectPage * projectPageSize,
    (projectPage + 1) * projectPageSize,
  );

  useEffect(() => {
    setSelectedProjectId(null);
    setSelectedSurveyId(null);
    setProjectPage(0);
    setSurveyPage(0);
    if (hostReady) void activate(port, ownerUserId, projects);
    else reset();
    return reset;
  }, [activate, hostReady, ownerUserId, port, projectIdentity, reset]);

  useEffect(() => {
    if (!hostReady || projects.length === 0) return undefined;
    const timer = window.setInterval(() => {
      if (document.visibilityState === "visible") void refresh(port);
    }, 30_000);
    return () => window.clearInterval(timer);
  }, [hostReady, port, projectIdentity, refresh]);

  useEffect(() => {
    if (selectedProjectId && !projects.some((project) => project.id === selectedProjectId)) {
      setSelectedProjectId(null);
      setSelectedSurveyId(null);
    }
  }, [projects, selectedProjectId]);

  useEffect(() => {
    if (selectedSurveyId && !surveys.some((survey) => survey.surveyId === selectedSurveyId)) {
      setSelectedSurveyId(null);
    }
  }, [selectedSurveyId, surveys]);

  useEffect(() => {
    setProjectPage((current) => Math.min(current, projectPageCount - 1));
  }, [projectPageCount]);

  useEffect(() => {
    setSurveyPage((current) => Math.min(current, surveyPageCount - 1));
  }, [surveyPageCount]);

  if (!hostReady) {
    return <SurveyState icon="⌁" title="正在连接本机服务" detail="连接就绪后会自动读取需求调研。" />;
  }

  if (selectedSurvey && selectedProject) {
    return (
      <RequirementSurveyDetail
        isSubmitting={submittingSurveyIds.includes(selectedSurvey.surveyId)}
        ownerUserId={ownerUserId}
        port={port}
        survey={selectedSurvey}
        onBack={() => setSelectedSurveyId(null)}
        onOpenConversation={onOpenConversation}
        onOpenTeam={onOpenTeam}
        onSubmit={(answers) => submit(port, selectedSurvey, answers)}
      />
    );
  }

  if (selectedProject) {
    return (
      <ProjectSurveyList
        error={error}
        isLoading={isLoading}
        project={selectedProject}
        surveys={selectedProjectSurveys}
        page={surveyPage}
        pageSize={surveyPageSize}
        onBack={() => {
          setSelectedProjectId(null);
          setSelectedSurveyId(null);
          setSurveyPage(0);
        }}
        onOpen={setSelectedSurveyId}
        onPageChange={setSurveyPage}
        onPageSizeChange={(size) => {
          setSurveyPageSize(size);
          setSurveyPage(0);
        }}
        onRefresh={() => void refresh(port)}
      />
    );
  }

  const openCount = surveys.filter((survey) => survey.status === "open").length;
  const resolvedCount = surveys.filter((survey) => survey.status === "resolved").length;
  return (
    <section aria-label="需求调研中心" className="requirement-survey-center">
      <SurveyHero openCount={openCount} resolvedCount={resolvedCount} />
      {error && <SurveyError message={error} onRetry={() => void refresh(port)} />}
      {projects.length === 0 ? (
        <SurveyState icon="▱" title="暂无项目" detail="创建项目后，可以在这里查看主聊天或任务发起的需求调研。" />
      ) : (
        <>
          <div className="requirement-survey-section-title">
            <div><h2>项目</h2><p>选择项目查看主聊天与任务的调研记录</p></div>
            <button aria-label="刷新需求调研" disabled={isLoading} onClick={() => void refresh(port)} type="button">↻</button>
          </div>
          <div className="requirement-survey-project-grid">
            {visibleProjects.map((project) => {
              const projectSurveys = surveys.filter((survey) => survey.projectId === project.id);
              const open = projectSurveys.filter((survey) => survey.status === "open").length;
              const resolved = projectSurveys.filter((survey) => survey.status === "resolved").length;
              return (
                <button key={project.id} onClick={() => {
                  setSelectedProjectId(project.id);
                  setSelectedSurveyId(null);
                  setSurveyPage(0);
                }} type="button">
                  <span aria-hidden="true" className={`requirement-survey-project-icon ${open > 0 ? "is-open" : ""}`}><FolderIcon /></span>
                  <span className="requirement-survey-project-copy">
                    <strong>{project.title}</strong>
                    <small>{projectSurveys.length === 0 ? "暂无需求调研" : `共 ${projectSurveys.length} 张调研单`}</small>
                    <span><em className={open > 0 ? "is-open" : ""}>{open} 待填写</em><em className={resolved > 0 ? "is-resolved" : ""}>{resolved} 已提交</em></span>
                  </span>
                  <b aria-hidden="true">›</b>
                </button>
              );
            })}
          </div>
          <SurveyPagination
            label="项目"
            page={projectPage}
            pageCount={projectPageCount}
            pageSize={projectPageSize}
            total={projects.length}
            onPageChange={setProjectPage}
            onPageSizeChange={(size) => {
              setProjectPageSize(size);
              setProjectPage(0);
            }}
          />
          {isLoading && surveys.length === 0 && <div className="requirement-survey-loading"><span className="mini-spinner" />正在读取需求调研…</div>}
        </>
      )}
    </section>
  );
}

function SurveyHero({ openCount, resolvedCount }: { openCount: number; resolvedCount: number }) {
  return (
    <header className="requirement-survey-hero">
      <span className="requirement-survey-hero__icon" aria-hidden="true"><ClipboardListIcon /></span>
      <div><h2>需求调研</h2><p>了解你的需求，整理目标与后续方案</p></div>
      <dl>
        <div><dt>待填写</dt><dd className="is-open">{openCount}</dd></div>
        <div><dt>已提交</dt><dd className="is-resolved">{resolvedCount}</dd></div>
      </dl>
    </header>
  );
}

function ProjectSurveyList({
  project,
  surveys,
  isLoading,
  error,
  page,
  pageSize,
  onBack,
  onOpen,
  onPageChange,
  onPageSizeChange,
  onRefresh,
}: {
  project: { id: string; title: string };
  surveys: RequirementSurvey[];
  isLoading: boolean;
  error: string | null;
  page: number;
  pageSize: number;
  onBack(): void;
  onOpen(id: string): void;
  onPageChange(page: number): void;
  onPageSizeChange(size: number): void;
  onRefresh(): void;
}) {
  const allOpen = surveys.filter((survey) => survey.status === "open");
  const allResolved = surveys.filter((survey) => survey.status === "resolved");
  const pageCount = Math.max(1, Math.ceil(surveys.length / pageSize));
  const pagedSurveys = surveys.slice(page * pageSize, (page + 1) * pageSize);
  const open = pagedSurveys.filter((survey) => survey.status === "open");
  const resolved = pagedSurveys.filter((survey) => survey.status === "resolved");
  const expired = pagedSurveys.filter((survey) => survey.status === "expired");
  return (
    <section aria-label={`${project.title}的需求调研`} className="requirement-survey-center">
      <header className="requirement-survey-project-header">
        <button onClick={onBack} type="button">‹ 返回项目列表</button>
        <span aria-hidden="true"><SurveyCheckIcon /></span>
        <div><h2>{project.title}</h2><p>填写调研，帮助 AI 理解你的目标、偏好和限制。提交后，AI 会根据你的回答整理需求与后续方案。</p></div>
        <dl><div><dt>全部调研</dt><dd>{surveys.length}</dd></div><div><dt>待你填写</dt><dd>{allOpen.length}</dd></div><div><dt>已提交</dt><dd>{allResolved.length}</dd></div></dl>
        <button aria-label="刷新当前项目需求调研" disabled={isLoading} onClick={onRefresh} type="button">↻</button>
      </header>
      {error && <SurveyError message={error} onRetry={onRefresh} />}
      {isLoading && surveys.length === 0 ? (
        <SurveyState icon="…" title="正在读取需求调研" detail="正在从本机 Host 获取当前项目的调研记录。" loading />
      ) : surveys.length === 0 ? (
        <SurveyState icon="☷" title="暂无需求调研" detail="本项目的主聊天或任务还没有发起调研。" />
      ) : (
        <div className="requirement-survey-list-sections">
          {open.length > 0 && <SurveySection title="待填写" surveys={open} onOpen={onOpen} />}
          {resolved.length > 0 && <SurveySection title="已提交" surveys={resolved} onOpen={onOpen} />}
          {expired.length > 0 && <SurveySection title="已失效" surveys={expired} onOpen={onOpen} />}
          <SurveyPagination
            label="调研"
            page={page}
            pageCount={pageCount}
            pageSize={pageSize}
            total={surveys.length}
            onPageChange={onPageChange}
            onPageSizeChange={onPageSizeChange}
          />
        </div>
      )}
    </section>
  );
}

function SurveySection({ title, surveys, onOpen }: { title: string; surveys: RequirementSurvey[]; onOpen(id: string): void }) {
  return (
    <section className="requirement-survey-list-section">
      <h3><span aria-hidden="true">{title === "待填写" ? <PencilIcon /> : <CheckSealIcon />}</span>{title}<em>{surveys.length}</em></h3>
      <div className="requirement-survey-card-grid">
        {surveys.map((survey) => (
          <button key={survey.surveyId} onClick={() => onOpen(survey.surveyId)} type="button">
            <span className={`requirement-survey-card-icon is-${survey.status}`} aria-hidden="true">{survey.status === "open" ? <PencilIcon /> : <CheckSealIcon />}</span>
            <span><strong>{survey.title}</strong>{survey.description && <p>{survey.description}</p>}<small>{survey.questions.length} 个问题 · {survey.sourceTaskId ? "任务" : "主聊天"} · {formatSurveyTime(survey.createdAtUnixMs)}</small></span>
            <em className={`is-${survey.status}`}>{title}</em>
            <b aria-hidden="true">›</b>
          </button>
        ))}
      </div>
    </section>
  );
}

function SurveyPagination({
  label,
  page,
  pageCount,
  pageSize,
  total,
  onPageChange,
  onPageSizeChange,
}: {
  label: string;
  page: number;
  pageCount: number;
  pageSize: number;
  total: number;
  onPageChange(page: number): void;
  onPageSizeChange(size: number): void;
}) {
  const start = total === 0 ? 0 : page * pageSize + 1;
  const end = Math.min(total, start + pageSize - 1);
  return (
    <footer aria-label={`${label}分页`} className="requirement-survey-pagination">
      <span>{start}–{end} / {total}</span>
      <div>
        <label>
          <span className="sr-only">{label}每页</span>
          <select aria-label={`${label}每页`} onChange={(event) => onPageSizeChange(Number(event.target.value))} value={pageSize}>
            {[10, 20, 50].map((size) => <option key={size} value={size}>{size} / 页</option>)}
          </select>
        </label>
        <button aria-label={`${label}上一页`} disabled={page === 0} onClick={() => onPageChange(page - 1)} type="button">‹</button>
        <span>{page + 1} / {pageCount}</span>
        <button aria-label={`${label}下一页`} disabled={page + 1 >= pageCount} onClick={() => onPageChange(page + 1)} type="button">›</button>
      </div>
    </footer>
  );
}

export function RequirementSurveyDetail({
  embedded, submitLabel, english,
  survey,
  isSubmitting,
  ownerUserId,
  port,
  onBack,
  onOpenConversation,
  onOpenTeam,
  onSubmit,
}: {
  embedded?: boolean;
  submitLabel?: string;
  english?: boolean;
  survey: RequirementSurvey;
  isSubmitting: boolean;
  ownerUserId: string;
  port: RequirementSurveyPort;
  onBack(): void;
  onOpenConversation?(projectId: string, conversationId: string): void;
  onOpenTeam?(roomId: string, todoId: string): void;
  onSubmit(answers: RequirementSurveyAnswers): Promise<boolean>;
}) {
  const [answers, setAnswers] = useState<RequirementSurveyAnswers>(() => survey.answers ?? requirementDraft(ownerUserId, survey) ?? {});
  useEffect(() => { requirementDraft(ownerUserId, survey, answers); }, [answers, ownerUserId, survey]);
  const requiredQuestions = survey.questions.filter(q => q.required);
  const progress = requiredQuestions.filter(q => isRequirementSurveySubmissionValid({ ...survey, questions: [q] }, answers)).length;
  const canSubmit = isRequirementSurveySubmissionValid(survey, answers);
  const setTextAnswer = (questionId: string, required: boolean, value: string) => {
    setAnswers((current) => {
      if (!required && value.length === 0) {
        const next = { ...current };
        delete next[questionId];
        return next;
      }
      return { ...current, [questionId]: value };
    });
  };
  const toggleChoiceAnswer = (questionId: string, option: string, required: boolean) => {
    setAnswers((current) => {
      const next = toggleRequirementSurveyChoice(current, questionId, option);
      if (!required && Array.isArray(next[questionId]) && next[questionId].length === 0) {
        delete next[questionId];
      }
      return next;
    });
  };
  return (
    <section aria-label="需求调研详情" className="requirement-survey-detail">
      {!embedded && <div className="requirement-survey-detail__back"><button onClick={onBack} type="button">‹ 返回调研列表</button></div>}
      <div className="requirement-survey-detail__content">
        {embedded ? <>{survey.description && <p>{survey.description}</p>}{survey.status === "open" && <small>{english ? "Required" : "必填"} {progress}/{requiredQuestions.length}</small>}</> : <header><span>{survey.sourceTaskId ? "任务需求调研" : "主聊天需求调研"}</span><em className={`is-${survey.status}`}>{survey.status === "open" ? "等待你的输入" : survey.status === "resolved" ? "已提交" : "已失效"}</em><h2>{survey.title}</h2>{survey.description && <p>{survey.description}</p>}</header>}
        {survey.questions.map((question, index) => (
          <fieldset disabled={survey.status !== "open" || isSubmitting} key={question.questionId}>
            <legend>{index + 1}. {question.prompt}{question.required && <em> *</em>}</legend>
            {question.responseKind === "text" ? (
              <textarea
                aria-label={question.prompt}
                maxLength={16_000}
                onChange={(event) => setTextAnswer(question.questionId, question.required, event.target.value)}
                value={typeof answers[question.questionId] === "string" ? answers[question.questionId] as string : ""}
              />
            ) : question.responseKind === "boolean" ? (
              <div className="requirement-survey-detail__choices">
                {[true, false].map((value) => <label className={answers[question.questionId] === value ? "is-selected" : ""} key={String(value)}><input checked={answers[question.questionId] === value} name={survey.surveyId + "/" + question.questionId} onChange={() => setAnswers((current) => ({ ...current, [question.questionId]: value }))} type="radio" />{english ? value ? "Yes" : "No" : value ? "是" : "否"}</label>)}
              </div>
            ) : (
              <div className="requirement-survey-detail__choices is-stacked">
                {question.options.map((option, optionIndex) => {
                  const multiple = question.responseKind === "multiple_choice";
                  const selected = multiple
                    ? Array.isArray(answers[question.questionId]) && (answers[question.questionId] as string[]).includes(option)
                    : answers[question.questionId] === option;
                  return <label className={selected ? "is-selected" : ""} key={option}><input aria-label={option} checked={selected} name={survey.surveyId + "/" + question.questionId} onChange={() => multiple ? toggleChoiceAnswer(question.questionId, option, question.required) : setAnswers((current) => ({ ...current, [question.questionId]: option }))} type={multiple ? "checkbox" : "radio"} /><span>{option}</span><small>{optionLetter(optionIndex)}</small></label>;
                })}
              </div>
            )}
          </fieldset>
        ))}
        {survey.status === "open" ? (
          <footer><span>{!canSubmit && (english ? "Complete required questions" : "请完成所有必填题")}</span><button className="primary-button" disabled={!canSubmit || isSubmitting} onClick={() => void onSubmit(answers)} type="button">{isSubmitting ? "…" : submitLabel ?? "提交并继续"}</button></footer>
        ) : embedded ? null : survey.status === "expired" ? (
          <p>原对话或任务已结束，这份调研无法提交。你可以回到原对话继续说明需求。</p>
        ) : (
          <>
            <div className="requirement-survey-detail__resolved">✓ 你的回答已提交。下方可查看方案或后续回复。</div>
            <RequirementSurveyFollowUpPanel ownerUserId={ownerUserId} port={port} survey={survey} onOpenConversation={onOpenConversation} onOpenTeam={onOpenTeam} />
          </>
        )}
      </div>
    </section>
  );
}

function RequirementSurveyFollowUpPanel({
  ownerUserId,
  port,
  survey,
  onOpenConversation,
  onOpenTeam,
}: {
  ownerUserId: string;
  port: RequirementSurveyPort;
  survey: RequirementSurvey;
  onOpenConversation?(projectId: string, conversationId: string): void;
  onOpenTeam?(roomId: string, todoId: string): void;
}) {
  const snapshot = useRequirementSurveyFollowUpStore((state) => state.snapshot);
  const isLoading = useRequirementSurveyFollowUpStore((state) => state.isLoading);
  const action = useRequirementSurveyFollowUpStore((state) => state.action);
  const error = useRequirementSurveyFollowUpStore((state) => state.error);
  const activate = useRequirementSurveyFollowUpStore((state) => state.activate);
  const refresh = useRequirementSurveyFollowUpStore((state) => state.refresh);
  const confirm = useRequirementSurveyFollowUpStore((state) => state.confirm);
  const adopt = useRequirementSurveyFollowUpStore((state) => state.adopt);
  const reset = useRequirementSurveyFollowUpStore((state) => state.reset);

  useEffect(() => {
    void activate(port, ownerUserId, survey);
    return reset;
  }, [activate, ownerUserId, port, reset, survey.projectId, survey.surveyId, survey.version]);

  useEffect(() => {
    if (!snapshot || (snapshot.followUp.status !== "processing"
      && snapshot.planFollowUp?.status !== "processing")) return undefined;
    const timer = window.setInterval(() => {
      if (document.visibilityState === "visible") void refresh(port);
    }, 5_000);
    return () => window.clearInterval(timer);
  }, [port, refresh, snapshot]);

  const planReady = snapshot?.item ? reviewable(snapshot.item) : snapshot?.planFollowUp?.status === "completed"
    || snapshot?.planFollowUp?.status === "completed_without_reply";
  return (
    <section aria-label="方案与后续回复" className="requirement-survey-follow-up">
      <header><div><span aria-hidden="true">▤</span><strong>方案与后续回复</strong></div><button aria-label="刷新方案与后续回复" disabled={isLoading || action != null} onClick={() => void refresh(port)} type="button">↻</button></header>
      {error && <SurveyError message={error} onRetry={() => void refresh(port)} />}
      {isLoading && !snapshot ? (
        <div className="requirement-survey-follow-up__status"><span className="mini-spinner" />正在读取后续结果…</div>
      ) : snapshot?.plan ? (
        <div className="requirement-survey-plan">
          <div className="requirement-survey-plan__meta"><span>方案版本 r{snapshot.plan.revision}</span>{snapshot.plan.confirmedAtUnixMs != null ? <em className="is-confirmed">✓ 方案已确认</em> : <em>等待确认</em>}</div>
          <h3>{snapshot.plan.title}</h3>
          <SafeMarkdownDocument markdown={snapshot.plan.markdown} />
          {snapshot.plan.confirmedAtUnixMs == null ? (
            <div className="requirement-survey-plan__action">
              <p>确认将固定本版，原流程可按已有授权继续。</p>
              {!planReady && <FollowUpStatus followUp={snapshot.planFollowUp} />}
              <button className="primary-button" disabled={!planReady || action != null} onClick={() => void confirm(port)} type="button">{action === "confirm" ? "确认中…" : "确认当前方案"}</button>
            </div>
          ) : (
            <div className="requirement-survey-plan__confirmed">
              <strong>方案已确认</strong>
              <p>当前版本已固定。请在原对话中查看后续进度。</p>
              {(snapshot.sourceTeamRoute ? onOpenTeam : onOpenConversation) && (
                <button
                  className="primary-button"
                  onClick={() => {
                    if (snapshot.sourceTeamRoute) {
                      onOpenTeam?.(snapshot.sourceTeamRoute.roomId, snapshot.sourceTeamRoute.todoId);
                    } else {
                      onOpenConversation?.(snapshot.plan!.projectId, snapshot.plan!.sourceConversationId);
                    }
                  }}
                  type="button"
                >返回原对话，安排下一步</button>
              )}
            </div>
          )}
        </div>
      ) : (
        <div className="requirement-survey-follow-up__body">
          <FollowUpStatus followUp={snapshot?.followUp ?? null} />
          {snapshot?.followUp.status === "completed" && (
            <><p>这份历史回复尚未保存为方案版本。保存后可审阅并单独确认。</p><button className="primary-button" disabled={action != null} onClick={() => void adopt(port)} type="button">{action === "adopt" ? "保存中…" : "保存为待审方案"}</button></>
          )}
        </div>
      )}
    </section>
  );
}

function FollowUpStatus({ followUp }: { followUp: import("../domain/requirementSurvey").RequirementSurveyFollowUp | null }) {
  if (!followUp) return <div className="requirement-survey-follow-up__status"><span className="mini-spinner" />正在读取后续结果…</div>;
  if (followUp.status === "completed" && followUp.markdown) return <SafeMarkdownDocument markdown={followUp.markdown} />;
  const messages: Record<typeof followUp.status, string> = {
    awaiting_answers: "请先填写并提交调研。",
    processing: "正在根据你的回答整理需求与后续方案…",
    completed: "后续回复已完成。",
    completed_without_reply: "后续处理已结束，暂无方案回复。请在原对话中查看详情。",
    waiting_for_input: "还需要补充信息，请查看待填写调研或原对话。",
    needs_review: "后续处理已暂停，请在原对话中查看需要处理的事项。",
    failed: "后续处理未完成，请在原对话中查看原因并重试。",
    cancelled: "后续处理已取消，你提交的回答仍已保留。",
  };
  return <div className={`requirement-survey-follow-up__status is-${followUp.status}`}>{followUp.status === "processing" && <span className="mini-spinner" />}{messages[followUp.status]}</div>;
}

export function SafeMarkdownDocument({ markdown }: { markdown: string }) {
  return (
    <article aria-label="方案正文" className="requirement-survey-markdown">
      {markdown.split(/\n{2,}/u).map((block, index) => {
        const value = block.trim();
        if (!value) return null;
        const heading = /^(#{1,4})\s+(.+)$/u.exec(value);
        if (heading) return <h4 key={index}>{heading[2]}</h4>;
        const lines = value.split("\n");
        if (lines.every((line) => /^[-*]\s+/u.test(line))) {
          return <ul key={index}>{lines.map((line, lineIndex) => <li key={lineIndex}>{line.replace(/^[-*]\s+/u, "")}</li>)}</ul>;
        }
        if (lines.every((line) => /^\d+\.\s+/u.test(line))) {
          return <ol key={index}>{lines.map((line, lineIndex) => <li key={lineIndex}>{line.replace(/^\d+\.\s+/u, "")}</li>)}</ol>;
        }
        return <p key={index}>{lines.map((line, lineIndex) => <span key={lineIndex}>{line}{lineIndex < lines.length - 1 && <br />}</span>)}</p>;
      })}
    </article>
  );
}

function SurveyError({ message, onRetry }: { message: string; onRetry(): void }) {
  return <div className="requirement-survey-error" role="alert"><span>!</span><p>{message}</p><button onClick={onRetry} type="button">重试</button></div>;
}

function SurveyState({ icon, title, detail, loading = false }: { icon: string; title: string; detail: string; loading?: boolean }) {
  return <div className="requirement-survey-state">{loading ? <span className="mini-spinner" /> : <span aria-hidden="true">{icon}</span>}<strong>{title}</strong><p>{detail}</p></div>;
}

function formatSurveyTime(timestamp: number) {
  return new Intl.DateTimeFormat("zh-CN", { dateStyle: "medium", timeStyle: "short" }).format(new Date(timestamp));
}

function optionLetter(index: number) {
  return index >= 0 && index < 26 ? String.fromCharCode(65 + index) : String(index + 1);
}

function ClipboardListIcon() {
  return <svg aria-hidden="true" fill="none" viewBox="0 0 24 24"><path d="M9 5.25H6.75A1.75 1.75 0 0 0 5 7v12.25A1.75 1.75 0 0 0 6.75 21h10.5A1.75 1.75 0 0 0 19 19.25V7a1.75 1.75 0 0 0-1.75-1.75H15M9 5.25A2 2 0 0 1 11 3h2a2 2 0 0 1 2 2.25M9 5.25h6M8.5 10h1m2.5 0h3.5M8.5 14h1m2.5 0h3.5M8.5 18h1m2.5 0h3.5" stroke="currentColor" strokeLinecap="round" strokeLinejoin="round" strokeWidth="1.8" /></svg>;
}

function FolderIcon() {
  return <svg aria-hidden="true" fill="currentColor" viewBox="0 0 24 24"><path d="M3.5 6.75c0-1.1.9-2 2-2h4.1c.55 0 1.08.23 1.46.63l1.12 1.17c.19.2.45.3.72.3h5.6c1.1 0 2 .9 2 2v8.4c0 1.1-.9 2-2 2h-13c-1.1 0-2-.9-2-2V6.75Z" /></svg>;
}

function SurveyCheckIcon() {
  return <svg aria-hidden="true" fill="none" viewBox="0 0 24 24"><path d="M8.5 5.25h-2A1.75 1.75 0 0 0 4.75 7v12.25A1.75 1.75 0 0 0 6.5 21h11a1.75 1.75 0 0 0 1.75-1.75V7a1.75 1.75 0 0 0-1.75-1.75h-2M8.5 5.25A2 2 0 0 1 10.5 3h3a2 2 0 0 1 2 2.25M8.5 5.25h7M8.25 12l2.25 2.25L16 9" stroke="currentColor" strokeLinecap="round" strokeLinejoin="round" strokeWidth="1.8" /></svg>;
}

function PencilIcon() {
  return <svg aria-hidden="true" fill="none" viewBox="0 0 24 24"><path d="m14.75 5.25 4 4M5.5 18.5l1.1-4.35L15.9 4.8a1.75 1.75 0 0 1 2.48 0l.82.82a1.75 1.75 0 0 1 0 2.48l-9.35 9.3-4.35 1.1Z" stroke="currentColor" strokeLinecap="round" strokeLinejoin="round" strokeWidth="1.8" /></svg>;
}

function CheckSealIcon() {
  return <svg aria-hidden="true" fill="none" viewBox="0 0 24 24"><circle cx="12" cy="12" r="8.25" stroke="currentColor" strokeWidth="1.8" /><path d="m8.25 12.2 2.35 2.35 5.25-5.25" stroke="currentColor" strokeLinecap="round" strokeLinejoin="round" strokeWidth="1.8" /></svg>;
}
