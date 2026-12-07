import ChatOSCore

extension NativeLocalAgentPlatformToolCatalog {
  public static let requirementSurveyCreateToolName = "requirement_survey_create"
  public static let requirementPlanSaveToolName = "requirement_plan_save"
  public static let requirementSurveyTools: [LocalAgentJSONValue] = [
    taskTool(
      name: requirementSurveyCreateToolName,
      description: "Collect consequential user decisions in Requirement Survey when the user selects the survey or those decisions are needed to proceed. Project Main Chat, an authorized Agent team survey Todo, or a blocked Task can ask. For clear authorized implementation, dispatch through Task orchestration. Call alone and wait for submitted answers before dispatching work that depends on them.",
      properties: [
        "title": .object(["type": .string("string")]),
        "description": .object(["type": .string("string")]),
        "questions": .object([
          "type": .string("array"), "minItems": .number(1), "maxItems": .number(50),
          "items": .object([
            "type": .string("object"), "additionalProperties": .bool(false),
            "properties": .object([
              "question_id": .object(["type": .string("string")]),
              "prompt": .object(["type": .string("string")]),
              "response_kind": .object(["type": .string("string"),
                "enum": .array(["text", "single_choice", "multiple_choice", "boolean"].map(LocalAgentJSONValue.string))]),
              "required": .object(["type": .string("boolean")]),
              "options": .object(["type": .string("array"), "maxItems": .number(50),
                "items": .object(["type": .string("string")])]),
            ]),
            "required": .array(["question_id", "prompt", "response_kind"].map(LocalAgentJSONValue.string)),
          ]),
        ]),
      ], required: ["title", "questions"]
    ),
    taskTool(
      name: requirementPlanSaveToolName,
      description: "Publish or revise a versioned proposal for work that requires formal user review. Use the current planning Task, submitted Requirement Survey answers, or the matching program-bound plan. A review note in a historical Task result does not require publication. For clear authorized work without an applicable review prerequisite, use Task orchestration to dispatch it. The Host binds every internal ID, owner, project and source Run. Submit only expected_revision and markdown. Use expected_revision 0 for the initial draft and the current revision for a revision. In Main Chat, make this the final tool call. The Host waits for confirmation of that version in the UI and resumes the associated workflow. In a planning Task, finish with the same saved proposal.",
      properties: [
        "expected_revision": .object(["type": .string("integer"), "minimum": .number(0)]),
        "markdown": .object(["type": .string("string"), "minLength": .number(1), "maxLength": .number(65536)]),
      ], required: ["expected_revision", "markdown"]
    ),
  ]
}
