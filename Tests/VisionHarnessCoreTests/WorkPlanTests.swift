import XCTest
@testable import VisionHarnessCore

/// The step list `todo_write` keeps: a step is ticked with a short call, a call that is only nearly right still does
/// what was meant, and none wipes the plan by accident.
final class WorkPlanTests: XCTestCase {
    /// "✓ Read the code", "◐ Change it", "☐ Test it" as a list.
    private func plan(_ lines: [String]) -> [TodoItem] {
        lines.enumerated().map { index, line in
            let status: TodoItem.Status = line.hasPrefix("✓") ? .completed : (line.hasPrefix("◐") ? .inProgress : .pending)
            return TodoItem(id: "\(index + 1)", content: String(line.dropFirst(2)), status: status)
        }
    }

    /// The same the other way round.
    private func lines(_ items: [TodoItem]?) -> [String]? {
        items?.map { item in
            let mark: String
            switch item.status {
            case .completed: mark = "✓"
            case .inProgress: mark = "◐"
            case .pending: mark = "☐"
            }
            return "\(mark) \(item.content)"
        }
    }

    private func call(_ json: String, on plan: [TodoItem], isOurs: Bool = true, isAGuess: Bool = false) throws -> WorkPlan.Outcome {
        let object = try JSONSerialization.jsonObject(with: Data(json.utf8))
        return WorkPlan.apply(try XCTUnwrap(object as? [String: Any], json), to: plan, isOurs: isOurs, isAGuess: isAGuess)
    }

    private let fourSteps = ["✓ Read the code", "◐ Change it", "☐ Test it", "☐ Write it up"]

    // MARK: Writing and ticking

    func testANewPlanComesBackNumberedWithTheNextStepAndTheCallThatTicksIt() throws {
        let made = try call(#"{"todos":[{"content":"Read the code","status":"in_progress"},{"content":"Change it","status":"pending"},{"content":"Test it","status":"pending"}]}"#,
                            on: [])
        XCTAssertEqual(lines(made.items), ["◐ Read the code", "☐ Change it", "☐ Test it"])
        XCTAssertEqual(made.items?.map(\.id), ["1", "2", "3"])
        XCTAssertEqual(made.output, """
        Task list updated: 0 of 3 done.
        1. ◐ Read the code
        2. ☐ Change it
        3. ☐ Test it
        Now step 1 of 3: Read the code. As soon as it is done and checked: {"done":[1],"current":2}.
        """)
    }

    func testAShortCallTicksAStepAndStartsTheNext() throws {
        let made = try call(#"{"done":[2],"current":3}"#, on: plan(fourSteps))
        XCTAssertEqual(lines(made.items), ["✓ Read the code", "✓ Change it", "◐ Test it", "☐ Write it up"])
        XCTAssertTrue(made.output.hasPrefix("Task list updated: 2 of 4 done."), made.output)
        XCTAssertTrue(made.output.hasSuffix("Now step 3 of 4: Test it. As soon as it is done and checked: {\"done\":[3],\"current\":4}."),
                      made.output)
    }

    func testTheLastTickSaysThatEverythingIsDone() throws {
        let made = try call(#"{"done":[2,3,4]}"#, on: plan(fourSteps))
        XCTAssertTrue(made.output.hasPrefix("Task list updated: 4 of 4 done."), made.output)
        XCTAssertTrue(made.output.hasSuffix("Every step is done."), made.output)
    }

    /// Everything a small model may send when it means "step 2 is done".
    func testATickIsUnderstoodInManyWords() throws {
        let ways = [
            #"{"done":[2]}"#, #"{"done":2}"#, #"{"done":"2"}"#, #"{"done":"step 2"}"#, #"{"done":["2"]}"#,
            #"{"done":"Change it"}"#, #"{"done":["change it."]}"#, #"{"completed":[2]}"#, #"{"done":true}"#,
            #"{"done":[{"step":2}]}"#, #"{"done":[{"content":"Change it"}]}"#,
            #"{"done":[2],"current":0,"drop":[]}"#, #"{"todos":[],"done":[2]}"#, #"{"todos":null,"done":[2]}"#,
            #"{"todos":[{"content":"Change it","status":"completed"}]}"#,
            #"{"todos":[{"content":"Change it","status":"Done"}]}"#,
            #"{"todos":[{"content":"Change it","done":true}]}"#,
            #"{"todos":[{"content":"2. Change it","status":"completed"}]}"#,
            #"{"todos":[{"id":"2","status":"completed"}]}"#, #"{"todos":[{"content":"Step 2","status":"completed"}]}"#,
            #"{"todos":["[x] Change it"]}"#, #"{"todos":"2. ✓ Change it"}"#,
            #"{"todos":"[{\"content\":\"Change it\",\"status\":\"completed\"}]"}"#,
            // As the question at the end names it, and in nearly its words.
            #"{"todos":[{"content":"Step 2: Change it","status":"completed"}]}"#,
            #"{"todos":[{"content":"Step 2 of 4 - Change it","status":"completed"}]}"#,
            #"{"todos":["Step 2: ✓ Change it"]}"#, #"{"done":"Step 2: Change it"}"#,
            #"{"todos":[{"content":"Changed it","status":"completed"}]}"#, #"{"done":"Changed it"}"#,
            #"{"todos":[{"id":2,"content":"Change the code","status":"completed"}]}"#,
        ]
        for way in ways {
            let made = try call(way, on: plan(fourSteps))
            XCTAssertEqual(lines(made.items), ["✓ Read the code", "✓ Change it", "☐ Test it", "☐ Write it up"], way)
            XCTAssertTrue(made.output.contains("Next is step 3 of 4: Test it. When you start it: {\"current\":3}."), way)
        }
    }

    func testSeveralStepsAreTickedTogether() throws {
        for way in [#"{"done":[2,3]}"#, #"{"done":"2, 3"}"#, #"{"done":"2 and 3"}"#, #"{"done":"steps 2-3"}"#, #"{"done":["2-3"]}"#] {
            let made = try call(way, on: plan(fourSteps))
            XCTAssertEqual(lines(made.items), ["✓ Read the code", "✓ Change it", "✓ Test it", "☐ Write it up"], way)
        }
        XCTAssertEqual(WorkPlan.open(try XCTUnwrap(try call(#"{"done":"all"}"#, on: plan(fourSteps)).items)).count, 0)
    }

    func testAStepLeftStartedIsPointedOut() throws {
        let made = try call(#"{"current":3}"#, on: plan(fourSteps))
        XCTAssertEqual(lines(made.items), ["✓ Read the code", "◐ Change it", "◐ Test it", "☐ Write it up"])
        XCTAssertTrue(made.output.contains("Now step 3 of 4: Test it."), "the work is where it went on: \(made.output)")
        XCTAssertTrue(made.output.contains("Step 2 is still marked as started. If it is done: {\"done\":[2]}."), made.output)
        XCTAssertEqual(WorkPlan.currentLine(try XCTUnwrap(made.items)), "Step 3 of 4: Test it")
    }

    // MARK: Changing the plan

    func testAListWithSomeOfTheStepsUpdatesThoseAndKeepsTheRest() throws {
        let made = try call(#"{"todos":[{"content":"Change it","status":"completed"},{"content":"Test it","status":"in_progress"}]}"#,
                            on: plan(fourSteps))
        XCTAssertEqual(lines(made.items), ["✓ Read the code", "✓ Change it", "◐ Test it", "☐ Write it up"])
        XCTAssertTrue(made.output.contains("Not in the list you sent, so still open: 4."), made.output)
        XCTAssertTrue(made.output.contains("{\"drop\":[4]}"), made.output)
    }

    func testAStepFoundOnTheWayGoesInBehindTheOneItWasSentAfter() throws {
        let made = try call(#"{"todos":[{"content":"Change it"},{"content":"Move the old data","status":"pending"}]}"#,
                            on: plan(fourSteps))
        XCTAssertEqual(lines(made.items),
                       ["✓ Read the code", "◐ Change it", "☐ Move the old data", "☐ Test it", "☐ Write it up"])
        // By itself it goes to the end, and wipes nothing.
        let alone = #"{"todos":[{"content":"Move the old data","status":"pending"}]}"#
        XCTAssertEqual(lines(try call(alone, on: plan(fourSteps)).items), fourSteps + ["☐ Move the old data"])
        // Over a list from some earlier request it is a new one.
        XCTAssertEqual(lines(try call(alone, on: plan(fourSteps), isOurs: false).items), ["☐ Move the old data"])
    }

    /// A model that says the steps shorter than it wrote them means the same ones, and the user goes on reading the words
    /// that are on the screen.
    func testStepsSaidShorterAreTheSameSteps() throws {
        let settings = ["✓ Read the code", "◐ Add the option to the settings", "☐ Test the settings page", "☐ Write it up"]
        let after = ["✓ Read the code", "✓ Add the option to the settings", "◐ Test the settings page", "☐ Write it up"]
        let some = #"{"todos":[{"content":"Add option","status":"completed"},{"content":"Test settings page","status":"in_progress"}]}"#
        XCTAssertEqual(lines(try call(some, on: plan(settings)).items), after)
        let all = #"{"todos":[{"content":"Read code","status":"completed"},{"content":"Add option","status":"completed"},{"content":"Test settings page","status":"in_progress"},{"content":"Write up","status":"pending"}]}"#
        XCTAssertEqual(lines(try call(all, on: plan(settings)).items), after)
        // The number alone doesn't make it the same step: a new list counts from one as well.
        let other = #"{"todos":[{"id":1,"content":"Change the footer","status":"in_progress"},{"id":2,"content":"Test the footer","status":"pending"}]}"#
        XCTAssertEqual(lines(try call(other, on: plan(["✓ Change the header", "◐ Test the header", "☐ Ship it", "☐ Write it up"])).items),
                       ["◐ Change the footer", "☐ Test the footer"])
    }

    /// Two jobs often have a step in common ("Test it"). The old list isn't mended with the new one.
    func testANewListOverSomeOlderRequestsPlanIsAPlanOfItsOwn() throws {
        let old = plan(["✓ Read the code", "◐ Change the header", "☐ Test it", "☐ Write it up"])
        let new = #"{"todos":[{"content":"Change the footer","status":"in_progress"},{"content":"Test it","status":"pending"}]}"#
        XCTAssertEqual(lines(try call(new, on: old, isOurs: false).items), ["◐ Change the footer", "☐ Test it"])
        // One step by itself can still be a tick on it.
        let tick = #"{"todos":[{"content":"Test it","status":"completed"}]}"#
        XCTAssertEqual(lines(try call(tick, on: old, isOurs: false).items),
                       ["✓ Read the code", "◐ Change the header", "✓ Test it", "☐ Write it up"])
    }

    /// Nobody has said whether the plan is what this is about: the list says so by the steps that are in it.
    func testAListSaysWhetherAPlanThatMayBeMeantIs() throws {
        let waiting = plan(["☐ Build the page", "☐ Test it", "☐ Ship it"])
        let its = #"{"todos":[{"content":"Build the page","status":"completed"},{"content":"Test it","status":"in_progress"}]}"#
        XCTAssertEqual(lines(try call(its, on: waiting, isAGuess: true).items), ["✓ Build the page", "◐ Test it", "☐ Ship it"])
        let other = #"{"todos":[{"content":"Find the bug","status":"in_progress"},{"content":"Test it","status":"pending"}]}"#
        XCTAssertEqual(lines(try call(other, on: waiting, isAGuess: true).items), ["◐ Find the bug", "☐ Test it"])
    }

    func testANewListReplacesTheOldOne() throws {
        let other = #"{"todos":[{"content":"Draw the icon","status":"in_progress"},{"content":"Export it","status":"pending"}]}"#
        XCTAssertEqual(lines(try call(other, on: plan(fourSteps)).items), ["◐ Draw the icon", "☐ Export it"])
        // Every step in it: the plan as it is from now on, in the order it was sent.
        let sorted = #"{"todos":[{"content":"Read the code"},{"content":"Test it"},{"content":"Change it"},{"content":"Write it up"}]}"#
        XCTAssertEqual(lines(try call(sorted, on: plan(fourSteps)).items),
                       ["✓ Read the code", "☐ Test it", "◐ Change it", "☐ Write it up"], "a step without a status keeps its own")
        // A finished plan isn't added to.
        let next = #"{"todos":[{"content":"Test it","status":"in_progress"},{"content":"Ship it","status":"pending"}]}"#
        XCTAssertEqual(lines(try call(next, on: plan(["✓ Change it", "✓ Test it", "✓ Write it up"])).items),
                       ["◐ Test it", "☐ Ship it"])
    }

    func testAStepThatIsNotNeededIsTakenOut() throws {
        for way in [#"{"done":[2],"drop":[3]}"#, #"{"done":[2],"drop":"Test it"}"#,
                    #"{"done":[2],"todos":[{"content":"Test it","status":"cancelled"}]}"#] {
            let made = try call(way, on: plan(fourSteps))
            XCTAssertEqual(lines(made.items), ["✓ Read the code", "✓ Change it", "☐ Write it up"], way)
            XCTAssertEqual(made.items?.map(\.id), ["1", "2", "3"], way)
        }
    }

    func testOnlyAnEmptyListClearsThePlan() throws {
        let made = try call(#"{"todos":[]}"#, on: plan(fourSteps))
        XCTAssertEqual(made.items?.count, 0)
        XCTAssertEqual(made.output, "Task list cleared.")
        for unreadable in [#"{"todos":[{"foo":1}]}"#, #"{"todos":""}"#, #"{"todos":7}"#, "{}"] {
            let refused = try call(unreadable, on: plan(fourSteps))
            XCTAssertNil(refused.items, unreadable)
            XCTAssertTrue(refused.output.hasPrefix("Error: say what changed"), unreadable)
        }
    }

    func testStepsThatAreCalledByNumbersAreStillAPlan() throws {
        let made = try call(#"{"todos":[{"content":"Step 1","status":"in_progress"},{"content":"Step 2","status":"pending"}]}"#, on: [])
        XCTAssertEqual(lines(made.items), ["◐ Step 1", "☐ Step 2"])
    }

    // MARK: What can't be done

    func testAStepThePlanDoesNotHaveIsNamed() throws {
        let refused = try call(#"{"done":[9]}"#, on: plan(fourSteps))
        XCTAssertNil(refused.items, "nothing changed")
        XCTAssertTrue(refused.output.hasPrefix("Error: the plan has no step 9. It is:\n1. ✓ Read the code"), refused.output)
        let partly = try call(#"{"done":[2,9]}"#, on: plan(fourSteps))
        XCTAssertEqual(lines(partly.items)?[1], "✓ Change it")
        XCTAssertTrue(partly.output.contains("(No step 9 in the plan.)"), partly.output)
    }

    func testATickWithoutAPlanAsksForOne() throws {
        let refused = try call(#"{"done":[1]}"#, on: [])
        XCTAssertNil(refused.items)
        XCTAssertTrue(refused.output.hasPrefix("Error: there is no plan yet."), refused.output)
    }

    func testTheToolsParametersAreJSONAndNothingInThemIsRequired() throws {
        let object = try JSONSerialization.jsonObject(with: Data(TodoWriteTool.spec.parameters.utf8))
        let fields = try XCTUnwrap(object as? [String: Any])
        XCTAssertNil(fields["required"], "a tick needs no list")
        let properties = try XCTUnwrap(fields["properties"] as? [String: Any])
        XCTAssertEqual(Set(properties.keys), ["todos", "done", "current", "drop"])
    }

    // MARK: Saying where it stands

    func testTheHeadlineTellsTheTruth() {
        let half = plan(fourSteps)
        XCTAssertEqual(WorkPlan.headline(half, live: true), "1 of 4 steps done")
        XCTAssertEqual(WorkPlan.headline(half, live: false), "Ended with 3 of 4 steps open")
        XCTAssertEqual(WorkPlan.headline(plan(["✓ A", "✓ B"]), live: false), "All 2 steps done")
        XCTAssertEqual(WorkPlan.headline(plan(["✓ A", "✓ B"]), live: true), "All 2 steps done")
        XCTAssertEqual(WorkPlan.headline(plan(["✓ A"]), live: false), "The step is done")
        XCTAssertEqual(WorkPlan.headline(plan(["☐ A", "☐ B"]), live: false), "2 steps, none ticked off", "a plan nobody began")
        XCTAssertEqual(WorkPlan.currentLine(half), "Step 2 of 4: Change it")
        XCTAssertNil(WorkPlan.currentLine(plan(["✓ A"])))
        XCTAssertTrue(WorkPlan.isDone(plan(["✓ A"])))
        XCTAssertFalse(WorkPlan.isDone([]))
    }

    func testAListIsKeptAndReadBack() throws {
        let kept = try XCTUnwrap(WorkPlan.stored(plan(fourSteps)))
        XCTAssertEqual(lines(WorkPlan.read(kept)), fourSteps)
        XCTAssertNil(WorkPlan.read(nil))
        XCTAssertNil(WorkPlan.read("Read the code"))
    }

    // MARK: The line in the transcript

    func testTicksNameTheStepsThatWereJustDone() {
        let before = plan(["◐ A", "☐ B", "☐ C", "☐ D"])
        func line(_ after: [String]) -> String? { PlanTicks(from: before, to: plan(after))?.line }
        XCTAssertEqual(line(["✓ A", "◐ B", "☐ C", "☐ D"]), "Step 1 of 4: A")
        XCTAssertEqual(line(["✓ A", "✓ B", "☐ C", "☐ D"]), "Steps 1 and 2 of 4: A · B")
        XCTAssertEqual(line(["✓ A", "✓ B", "✓ C", "☐ D"]), "Steps 1–3 of 4: A · B · C")
        XCTAssertEqual(line(["✓ A", "✓ B", "☐ C", "✓ D"]), "Steps 1, 2 and 4 of 4: A · B · D")
        XCTAssertNil(line(["◐ A", "◐ B", "☐ C", "☐ D"]), "a step that is only started is no tick")
    }

    func testAStepIsTickedOnlyOnce() {
        let before = plan(["✓ Read the code", "◐ Change it"])
        XCTAssertNil(PlanTicks(from: before, to: before))
        XCTAssertNil(PlanTicks(from: before, to: plan(["✓ Read all of the code", "◐ Change it"])), "only its words changed")
        XCTAssertNil(PlanTicks(from: [], to: before), "done before there was a plan")
        XCTAssertNil(PlanTicks(from: before, to: plan(["✓ Draw", "☐ Export"])), "another plan")
        let grown = PlanTicks(from: before, to: plan(["✓ Read the code", "☐ Move the data", "✓ Change it"]))
        XCTAssertEqual(grown?.line, "Step 3 of 3: Change it")
    }

    func testTicksAreKeptAndReadBack() throws {
        let ticks = PlanTicks(steps: [.init(number: 2, content: "Change it")], total: 4)
        XCTAssertEqual(PlanTicks(stored: try XCTUnwrap(ticks.stored)), ticks)
        XCTAssertNil(PlanTicks(stored: nil))
        XCTAssertNil(PlanTicks(stored: "✓ Step 2 of 4"))
    }
}
