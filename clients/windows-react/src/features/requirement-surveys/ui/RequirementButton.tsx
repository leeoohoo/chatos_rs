import { openRequirements } from "../application/requirementNavigation";
import type { RequirementScope } from "../domain/requirementInbox";
import { useGeneralSettingsStore } from "../../general-settings/application/generalSettingsStore";

export function RequirementButton({ scope }: { scope: RequirementScope }) {
  const english = useGeneralSettingsStore(s => s.settings.interfaceLanguage === "en-US");
  return <button className="requirement-open" type="button" onClick={() => openRequirements(scope)}>
    {scope.survey_id ? english ? "View details" : "查看并处理" : english ? "Requirements & plans" : "需求与方案"}
  </button>;
}
