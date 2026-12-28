import { useEffect, useRef, useState, type ReactNode } from "react";
import { requirementDraft } from "../application/requirementNavigation";
import { changedLines, describeItem, reviewable } from "../domain/requirementInbox";
import type { RequirementSurveyPlan } from "../domain/requirementSurvey";
import type { RequirementInboxPort } from "../ports/RequirementSurveyPort";
import { RequirementSurveyDetail, SafeMarkdownDocument } from "./RequirementSurveyCenterView";

export async function readRecord(port: RequirementInboxPort, owner: string, id: string) {
  const [item] = (await port.inbox(owner, { survey_id: id }, null, 1)).items;
  if (!item || item.survey_id !== id) throw Error("需求不可用。");
  const project = item.project_resource_id;
  const survey = await port.read(owner, project, id);
  const open = item.phase === "answer" || item.phase === "collect";
  if (survey.sourceConversationId !== item.source_conversation_id || survey.surveyId !== id
    || survey.projectId !== project || (open && survey.status !== "open")
    || (!open && survey.status === "open" && item.phase !== "expired")) throw Error("状态已变化。");
  const plan = item.revision ? await port.version(owner, item, item.revision) : null;
  if (plan && (plan.sourceSurveyId !== item.plan_survey_id || plan.revision !== item.revision
    || (plan.confirmedAtUnixMs != null) !== (item.phase === "confirmed"))) throw Error("方案已变化。");
  const history = await Promise.all((item.evidence_ids.length ? item.evidence_ids : [id])
    .map(key => key === id ? survey : port.read(owner, project, key)));
  const reply = item.phase === "submitted" ? await port.loadFollowUp(owner, project, id) : null;
  return { item, survey, plan, history, open, reply: reply?.followUp.markdown };
}

export function RequirementRecord({ owner, port, id, epoch, refresh, retry, english, close, openTeam, openConversation }: {
  owner: string; port: RequirementInboxPort; id: string; epoch: number;
  refresh(): void; retry: ReactNode; english: boolean; close(): void;
  openTeam(room: string, todo: string): void;
  openConversation(project: string, conversation: string, reference?: string): boolean;
}) {
  const [record, setRecord] = useState<Awaited<ReturnType<typeof readRecord>>>();
  const [past, setPast] = useState<RequirementSurveyPlan>();
  const [note, setNote] = useState("");
  const [error, setError] = useState("");
  const [failed, setFailed] = useState(false);
  const [busy, setBusy] = useState(false);
  const writing = useRef(false);
  const tr = (zh: string, en: string) => english ? en : zh;
  useEffect(() => {
    let live = true;
    if (busy) return;
    void readRecord(port, owner, id).then(next => {
      if (!live || writing.current) return;
      requirementDraft(owner, next.open ? next.survey : { ...next.survey, status: "expired" });
      setRecord(next);
      setFailed(false);
    }).catch(() => { if (live) setFailed(true); });
    return () => { live = false; };
  }, [port, owner, id, epoch, busy]);
  useEffect(() => { setPast(undefined); setNote(""); }, [record?.plan?.revision]);

  async function write(action: () => Promise<unknown>) {
    if (writing.current) return false;
    writing.current = true;
    setBusy(true);
    setError("");
    let success = false;
    try {
      await action();
      success = true;
    } catch {
      setError(tr("操作未能核实，请核对刷新后的状态。", "Could not verify the action. Check the refreshed status."));
    } finally {
      writing.current = false;
      setRecord(undefined);
      setBusy(false);
      refresh();
    }
    return success;
  }

  if (failed) return <div className="requirement-inbox__body">{retry}</div>;
  if (!record) return <span className="mini-spinner" />;
  const { item, survey, plan, history, open, reply } = record;
  const project = survey.projectId;
  const form = (entry: typeof survey) => <RequirementSurveyDetail embedded english={english}
    key={entry.surveyId + "/" + entry.version} port={port} ownerUserId={owner} isSubmitting={busy} survey={entry}
    onBack={close} submitLabel={item.phase === "collect" ? tr("提交回答", "Submit answers") : tr("提交并继续规划", "Submit and continue planning")}
    onSubmit={answers => write(async () => {
      const saved = await port.resolveProjectRequirementSurvey(owner, project, id, survey.version, answers);
      if (saved.surveyId !== id || saved.projectId !== project || saved.status !== "resolved") throw Error();
      requirementDraft(owner, saved);
    })} />;
  const delta = past && plan && past.planId === plan.planId && past.revision < plan.revision
    ? changedLines(past.markdown, plan.markdown) : null;
  function cite(version: RequirementSurveyPlan) {
    navigate("[Plan v" + version.revision + " · " + version.planId + "] ");
  }
  function navigate(reference?: string) {
    if (item.team_id && item.source_task_id) openTeam(item.team_id, item.source_task_id);
    else if (!openConversation(project, reference ? plan!.sourceConversationId : survey.sourceConversationId, reference)) {
      setError(tr("原对话已不可用。", "Source unavailable."));
      return;
    }
    close();
  }

  return <div className="requirement-inbox__body">
    {error && <p role="alert">{error}</p>}
    <h2>{item.title}</h2>
    <p data-pending={item.pending}>{describeItem(item, english)}</p>
    {open ? form(survey) : <>
      {plan && <>
        <SafeMarkdownDocument markdown={plan.markdown} />
        {plan.revision > 1 && <details>
          <summary>{tr("对比历史版本", "Compare versions")}</summary>
          {Array.from({ length: plan.revision - 1 }, (_, index) => plan.revision - index - 1).map(revision =>
            <button key={revision} onClick={() => void port.version(owner, item, revision).then(setPast)
              .catch(() => setError(tr("无法读取历史版本。", "Could not load version.")))}>v{revision}</button>)}
          {past && delta && <>
            <h3>v{past.revision} → v{plan.revision}</h3>
            {delta.before && <del>{delta.before}</del>}
            {delta.after && <ins>{delta.after}</ins>}
            {!delta.before && !delta.after && <p>{tr("正文相同", "No text changes")}</p>}
            <details><summary>{tr("查看旧版全文", "Read earlier version")}</summary>
              <SafeMarkdownDocument markdown={past.markdown} />
            </details>
            {past.confirmedAtUnixMs != null && !item.team_id &&
              <button onClick={() => cite(past)}>{tr("引用此版", "Cite version")} v{past.revision}</button>}
          </>}
        </details>}
        {item.phase === "review" && <section>
          <p>{item.confirmation_effect === "deliver_plan" ? tr("只保存本版，暂不开发。", "Save this version without implementation.")
            : !reviewable(item) ? tr("请先核对原对话，待当前轮次结束后刷新。", "Check the original conversation and refresh after this turn.")
              : tr("确认后原流程可按已有授权继续。", "The workflow can resume under existing authorization.")}</p>
          <button className="primary-button" disabled={busy || !reviewable(item)}
            onClick={() => void write(async () => {
              const confirmed = await port.confirmPlan(owner, project, id, plan.revision, item);
              if (confirmed.planId !== plan.planId || confirmed.revision !== plan.revision
                || confirmed.markdown !== plan.markdown || confirmed.confirmedAtUnixMs == null) throw Error();
            })}>{item.confirmation_effect === "execute_plan" ? tr("确认并继续原任务", "Confirm and continue task")
              : tr("确认第 " + plan.revision + " 版", "Confirm version " + plan.revision)}</button>
          {item.can_revise && <details>
            <summary>{tr("提出修改", "Request changes")}</summary>
            <textarea aria-label={tr("修改意见", "Changes")} value={note} onChange={e => setNote(e.target.value)} />
            {new TextEncoder().encode(note).length > 1000 && <p role="alert">{tr("请缩短修改意见。", "Shorten your feedback.")}</p>}
            <button disabled={busy || !note.trim() || new TextEncoder().encode(note).length > 1000} onClick={() => void write(() => port.revise(owner, item, plan.sourceConversationId, note))}>
              {tr("提交修改意见", "Request a revision")}
            </button>
          </details>}
        </section>}
        {plan.confirmedAtUnixMs != null && !item.team_id && <button onClick={() => cite(plan)}>
          {tr("引用此版到原对话", "Add reference to original draft")}</button>}
        {!!item.tasks.length && <h3>{tr("引用此方案的任务", "Tasks using this plan")}</h3>}
        {item.tasks.map(task => <p key={task.task_id}>{task.title} · v{task.revision} · {task.status}</p>)}
      </>}
      {reply && <><SafeMarkdownDocument markdown={reply} /><button disabled={busy} onClick={() => void write(() => port.adoptPlan(owner, project, id))}>
        {tr("将历史回复保存为待审方案", "Save for review")}</button></>}
      {history.filter(entry => entry.questions.length > 0).map(entry =>
        <details key={entry.surveyId}><summary>{entry.title}</summary>
          {form(entry.status === "open" ? { ...entry, status: "expired" } : entry)}
        </details>)}
    </>}
    <footer><button onClick={() => navigate()}>{tr("返回来源", "Open source")}</button></footer>
  </div>;
}
