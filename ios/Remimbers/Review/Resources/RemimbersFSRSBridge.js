// Loaded after ts-fsrs.umd.js. Exposes a small JSON-in/JSON-out surface so
// Swift never has to know ts-fsrs's internal shapes - it only needs to
// agree with the web app's src/lib/fsrs.ts on which parameters to use,
// which this constructs the same way: fsrs(generatorParameters()).
(function () {
  var FSRS = globalThis.FSRS;
  var params = FSRS.generatorParameters();
  var scheduler = FSRS.fsrs(params);

  function dateFromMs(ms) {
    return new Date(ms);
  }
  function msFromDate(d) {
    return d ? d.getTime() : null;
  }

  function cardFromJSON(c) {
    return {
      due: dateFromMs(c.due),
      stability: c.stability,
      difficulty: c.difficulty,
      elapsed_days: 0,
      scheduled_days: c.scheduled_days,
      learning_steps: c.learning_steps,
      reps: c.reps,
      lapses: c.lapses,
      state: c.state,
      last_review: c.last_review != null ? dateFromMs(c.last_review) : undefined,
    };
  }

  // Mirrors `scheduler.next` as used by gradeCard in src/lib/review.ts.
  globalThis.__remimbersNext = function (cardJSON, nowMs, rating) {
    var card = cardFromJSON(JSON.parse(cardJSON));
    var now = dateFromMs(nowMs);
    var result = scheduler.next(card, now, rating);
    var after = result.card;
    var log = result.log;
    return JSON.stringify({
      after: {
        due: msFromDate(after.due),
        stability: after.stability,
        difficulty: after.difficulty,
        scheduled_days: after.scheduled_days,
        learning_steps: after.learning_steps,
        reps: after.reps,
        lapses: after.lapses,
        state: after.state,
      },
      log: {
        state: log.state,
        due: msFromDate(log.due),
        stability: log.stability,
        difficulty: log.difficulty,
        scheduled_days: log.scheduled_days,
        learning_steps: log.learning_steps,
        elapsed_days: log.elapsed_days,
        last_elapsed_days: log.last_elapsed_days,
      },
    });
  };

  // Mirrors the button-preview use of `scheduler.repeat` in Review.tsx:
  // the due date each rating would produce, without applying anything.
  globalThis.__remimbersPreview = function (cardJSON, nowMs) {
    var card = cardFromJSON(JSON.parse(cardJSON));
    var now = dateFromMs(nowMs);
    var recordLog = scheduler.repeat(card, now);
    var out = {};
    [1, 2, 3, 4].forEach(function (rating) {
      out[rating] = msFromDate(recordLog[rating].card.due);
    });
    return JSON.stringify(out);
  };

  // Mirrors `schedulerSnapshot` in src/lib/fsrs.ts.
  globalThis.__remimbersSchedulerSnapshot = function () {
    return JSON.stringify({
      version: FSRS.FSRSVersion,
      w: params.w,
      request_retention: params.request_retention,
      maximum_interval: params.maximum_interval,
      enable_fuzz: params.enable_fuzz,
      enable_short_term: params.enable_short_term,
      learning_steps: params.learning_steps,
      relearning_steps: params.relearning_steps,
    });
  };

  // Mirrors SESSION_HORIZON_MS in src/lib/fsrs.ts.
  globalThis.__remimbersSessionHorizonMs = function () {
    var steps = params.learning_steps
      .concat(params.relearning_steps)
      .map(FSRS.ConvertStepUnitToMinutes);
    var maxMin = steps.reduce(function (a, b) { return Math.max(a, b); }, 0);
    return (maxMin + 5) * 60000;
  };
})();
