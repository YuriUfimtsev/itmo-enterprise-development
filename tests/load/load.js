import http from 'k6/http';
import exec from 'k6/execution';
import { check, sleep } from 'k6';
import { Counter, Rate } from 'k6/metrics';

const BASE_URL = (__ENV.BASE_URL || 'http://localhost:8080').replace(/\/$/, '');
const RATE = Number(__ENV.RATE || 1);
const DURATION = __ENV.DURATION || '30s';
const VUS = Number(__ENV.VUS || 10);
const MIX = (__ENV.MIX || '70,20,10').split(',').map(Number);
const MEMBERS = Number(__ENV.MEMBERS || 20);
const SYNC_TIMEOUT = Number(__ENV.SYNC_TIMEOUT || 60);
const MODE = __ENV.MODE || 'baseline';

if (MIX.length !== 3 || MIX.some(Number.isNaN) || MIX[0] + MIX[1] + MIX[2] !== 100) {
  throw new Error(`MIX должен содержать три доли с суммой 100, получено: ${__ENV.MIX}`);
}
if (MODE !== 'baseline' && MODE !== 'fault') {
  throw new Error(`MODE должен быть baseline или fault, получено: ${MODE}`);
}

const dataErrors = new Counter('data_errors');
const unknownResults = new Counter('unknown_results');
const controlFailed = new Counter('control_failed');
const scenarioSuccess = new Rate('scenario_success');

const ACCEPT_NOT_FOUND = http.expectedStatuses(200, 400);

export const options = {
  setupTimeout: `${SYNC_TIMEOUT + 120}s`,
  scenarios: {
    club: {
      executor: 'constant-arrival-rate',
      rate: RATE,
      timeUnit: '1s',
      duration: DURATION,
      preAllocatedVUs: VUS,
      maxVUs: VUS,
    },
  },
  thresholds: Object.assign(
    {
      data_errors: ['count==0'],
      control_failed: ['count==0'],
      dropped_iterations: ['count==0'],
    },
    MODE === 'baseline'
      ? { http_req_failed: ['rate==0'], checks: ['rate==1'], unknown_results: ['count==0'] }
      : {},
  ),
};

function request(method, path, body, name, token, responseCallback) {
  const headers = { 'Content-Type': 'application/json' };
  if (token) {
    headers.Authorization = `Bearer ${token}`;
  }
  const params = { headers, tags: { name }, timeout: '10s' };
  if (responseCallback) {
    params.responseCallback = responseCallback;
  }
  return http.request(method, `${BASE_URL}${path}`, body === null ? null : JSON.stringify(body), params);
}

function requireOk(res, what) {
  if (!check(res, { [`подготовка: ${what}`]: (r) => r.status === 200 })) {
    throw new Error(`Не удалось выполнить «${what}»: HTTP ${res.status} ${res.body}`);
  }
  return res;
}

function findMember(token, email) {
  return request('GET', `/api/members?email=${encodeURIComponent(email)}`, null,
    'GET /api/members?email', token, ACCEPT_NOT_FOUND);
}

function assignRatePlan(token, email, ratePlanId, responseCallback) {
  return request('POST', '/api/members/assign-rate-plan', { memberEmail: email, ratePlanId },
    'POST /api/members/assign-rate-plan', token, responseCallback);
}

function createMember(token, email) {
  const res = request('POST', '/api/members',
    { firstName: 'Нагрузка', lastName: 'Посетитель', birthDate: '2000-01-01', email },
    'POST /api/members', token);
  if (check(res, { 'посетитель зарегистрирован': (r) => r.status === 200 })) {
    return res.json('id');
  }
  if (res.status >= 400 && res.status < 500) {
    return null;
  }
  const found = findMember(token, email);
  if (found.status === 200) {
    return found.json('id');
  }
  if (found.status !== 400) {
    unknownResults.add(1);
  }
  return null;
}

function registerVisit(token, memberId) {
  const res = request('POST', '/api/attendances', { memberId }, 'POST /api/attendances', token);
  if (!check(res, { 'посещение зарегистрировано': (r) => r.status === 200 })) {
    return false;
  }
  const correct = check(res, {
    'посетитель с действующим тарифом допущен': (r) => r.json('allowed') === true && r.json('memberId') === memberId,
  });
  if (!correct) {
    dataErrors.add(1);
  }
  return correct;
}

function findOrCreateUnlimitedPlan(token) {
  const search = requireOk(request('GET', '/api/rate-plans?policyType=Unlimited&daysDuration=365', null,
    'GET /api/rate-plans', token), 'поиск безлимитного тарифа');
  const embedded = search.json('_embedded');
  const plans = embedded ? Object.values(embedded)[0] : [];
  if (plans.length > 0) {
    return plans[0].id;
  }
  const created = requireOk(request('POST', '/api/rate-plans',
    { policyType: 'Unlimited', daysDuration: 365, price: 3000 }, 'POST /api/rate-plans', token),
  'создание безлимитного тарифа');
  return created.json('id');
}

function waitForRatePlanSync(token, email, ratePlanId) {
  const deadline = Date.now() + SYNC_TIMEOUT * 1000;
  while (Date.now() < deadline) {
    if (assignRatePlan(token, email, ratePlanId, ACCEPT_NOT_FOUND).status === 200) {
      return;
    }
    sleep(1);
  }
  throw new Error(`Тариф ${ratePlanId} не появился в member-service за ${SYNC_TIMEOUT} с`);
}

export function setup() {
  dataErrors.add(0);
  unknownResults.add(0);
  controlFailed.add(0);

  const runId = `${Date.now()}`;
  const admin = { email: `k6-admin-${runId}@load.test`, password: 'k6-password' };
  requireOk(request('POST', '/api/auth/register',
    { firstName: 'Нагрузка', lastName: 'Администратор', birthDate: '1990-01-01', ...admin },
    'POST /api/auth/register'), 'регистрация администратора');
  requireOk(request('POST', '/api/auth/confirm', { email: admin.email }, 'POST /api/auth/confirm'),
    'подтверждение администратора');
  const token = requireOk(request('POST', '/api/auth/login', admin, 'POST /api/auth/login'),
    'вход администратора').json('token');

  const ratePlanId = findOrCreateUnlimitedPlan(token);
  const members = [];
  for (let i = 0; i < MEMBERS; i++) {
    const email = `k6-${runId}-${i}@load.test`;
    const id = createMember(token, email);
    if (id === null) {
      throw new Error(`Не удалось зарегистрировать посетителя ${email}`);
    }
    members.push({ id, email });
  }
  waitForRatePlanSync(token, members[0].email, ratePlanId);
  for (const member of members.slice(1)) {
    requireOk(assignRatePlan(token, member.email, ratePlanId), 'назначение тарифа');
  }
  return { token, runId, ratePlanId, members };
}

function randomMember(data) {
  return data.members[Math.floor(Math.random() * data.members.length)];
}

function turnstile(data) {
  return registerVisit(data.token, randomMember(data).id);
}

function adminLookup(data) {
  const member = randomMember(data);
  const found = request('GET', `/api/members?email=${encodeURIComponent(member.email)}`, null,
    'GET /api/members?email', data.token);
  if (!check(found, { 'посетитель найден': (r) => r.status === 200 })) {
    return false;
  }
  if (!check(found, { 'найден тот же посетитель': (r) => r.json('id') === member.id })) {
    dataErrors.add(1);
    return false;
  }
  const plan = request('GET', `/api/rate-plans/${data.ratePlanId}`, null, 'GET /api/rate-plans/{id}', data.token);
  return check(plan, { 'тариф получен': (r) => r.status === 200 });
}

function newMember(data, email) {
  const memberId = createMember(data.token, email);
  if (memberId === null) {
    return false;
  }
  const assigned = assignRatePlan(data.token, email, data.ratePlanId);
  if (!check(assigned, { 'тариф назначен': (r) => r.status === 200 })) {
    return false;
  }
  return registerVisit(data.token, memberId);
}

export default function (data) {
  if (__ENV.TRACE_START && exec.scenario.iterationInTest === 0) {
    console.log("club_start=" + exec.scenario.startTime);
  }
  const roll = Math.random() * 100;
  let flow;
  let success;
  if (roll < MIX[0]) {
    flow = 'visit';
    success = turnstile(data);
  } else if (roll < MIX[0] + MIX[1]) {
    flow = 'lookup';
    success = adminLookup(data);
  } else {
    flow = 'signup';
    success = newMember(data, `k6-${data.runId}-new-${exec.scenario.iterationInTest}@load.test`);
  }
  scenarioSuccess.add(success, { flow });
}

export function teardown(data) {
  if (!newMember(data, `k6-${data.runId}-control@load.test`)) {
    controlFailed.add(1);
  }
}
