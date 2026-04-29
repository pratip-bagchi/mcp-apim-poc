# Project Plan: MCP Client → MCP Server → APIM POC

**Version:** 1.0  
**Date:** 2026-04-29  
**Based on Design:** LOW_LEVEL_DESIGN.md v1.0  
**Status:** Planning / Ready for Execution

---

## 1. Executive Summary

This document outlines the project plan for implementing the MCP POC demonstrating secure OAuth-protected MCP server integration with Azure API Management. The project is structured in **3 phases over 4 weeks** with clear milestones and deliverables.

**Goal:** Build and validate a working end-to-end proof of concept that demonstrates safe token handling, resource-bound authorization, and downstream API invocation patterns.

---

## 2. Project Scope & Objectives

### In Scope
- ✅ MCP Client implementation (reference)
- ✅ MCP Server with JWT token validation (C#)
- ✅ Entra ID app registrations and OAuth flow
- ✅ Azure APIM configuration with JWT policies
- ✅ Hello World backend service
- ✅ End-to-end integration testing
- ✅ Complete documentation
- ✅ Security validation

### Out of Scope
- ❌ Production hardening (TLS cert pinning, advanced WAF rules)
- ❌ Multi-tenant support
- ❌ OBO flow implementation (Phase 3 future work)
- ❌ Fine-grained policy engine (OPA/Cedar)
- ❌ Performance load testing
- ❌ Advanced observability (full APM instrumentation)

### Success Criteria
1. MCP Client obtains token scoped to MCP Server via OAuth
2. MCP Server validates token and extracts user identity
3. MCP Server calls APIM with server credentials + explicit user headers
4. APIM validates server token and forwards call to backend
5. Backend returns response with user context
6. E2E test passes with valid user authentication
7. Design rationale (why no token passthrough) documented and validated

---

## 3. Project Phases & Timeline

### Phase 1: Foundation & Setup (Week 1)
**Duration:** 5 days (2 weeks calendar)  
**Goal:** Establish infrastructure and configure authentication

**Tasks:**
1. **Azure Resource Provisioning** (Days 1-2)
   - [ ] Create Azure subscription and resource group
   - [ ] Create Container Registry for MCP Server image
   - [ ] Create App Service for backend
   - [ ] Create Azure API Management instance
   - [ ] Create Key Vault for secrets

2. **Entra ID Configuration** (Days 2-3)
   - [ ] Create MCP Client app registration
   - [ ] Create MCP Server app registration
   - [ ] Configure OAuth scopes and permissions
   - [ ] Generate client secrets
   - [ ] Document app IDs and tenant ID

3. **Initial Backend Deployment** (Day 3)
   - [ ] Deploy simple Hello World backend to App Service
   - [ ] Verify /hello endpoint responds with test data

4. **APIM Basic Setup** (Days 4-5)
   - [ ] Configure APIM API for /hello
   - [ ] Route to backend
   - [ ] Test basic connectivity (no auth)
   - [ ] Document APIM hostname and endpoints

**Deliverables:**
- Azure resources created and documented
- Entra ID app registrations with credentials
- Secrets stored in Key Vault
- Backend service running and responding
- APIM basic routing working
- Resource configuration document (IDs, URIs, etc.)

**Key Decisions:**
- Use managed identities where possible
- Store all secrets in Key Vault
- Use private endpoints for APIM (if time allows, else public with IP restrictions)

---

### Phase 2: MCP Server & Security (Week 2-3)
**Duration:** 8 days (2 weeks calendar)  
**Goal:** Implement and validate MCP Server with JWT validation

**Tasks:**

1. **MCP Server Project Setup** (Days 1-2)
   - [ ] Create C# project (ASP.NET Core 8)
   - [ ] Add NuGet dependencies:
     - `Microsoft.Identity.Client`
     - `Microsoft.IdentityModel.Tokens`
     - `System.IdentityModel.Tokens.Jwt`
     - `Azure.Security.KeyVault.Secrets`
     - `Azure.Identity`
   - [ ] Set up project structure:
     - `Models/` (TokenValidator, APIMClient)
     - `Services/` (AuthService, APIMService)
     - `Middleware/` (BearerTokenMiddleware)
     - `Controllers/` (MCP endpoints)
   - [ ] Configure dependency injection

2. **JWT Token Validation** (Days 2-3)
   - [ ] Implement `TokenValidator` class (from design)
   - [ ] Integrate with JWKS caching from Entra ID
   - [ ] Implement token validation middleware
   - [ ] Add claim extraction logic
   - [ ] Add unit tests for validation logic

3. **MCP Endpoint Implementation** (Days 4-5)
   - [ ] Create `GET /resource` endpoint (test endpoint)
   - [ ] Implement 401 response with Protected Resource Metadata
   - [ ] Add Bearer token requirement
   - [ ] Extract user claims on successful validation
   - [ ] Return MCP-compliant response

4. **APIM Client Integration** (Days 6-7)
   - [ ] Implement `APIMClient` class (from design)
   - [ ] Add logic to obtain app token (client credentials flow)
   - [ ] Implement downstream call to APIM /hello
   - [ ] Add user context headers (x-user-sub, x-correlation-id)
   - [ ] Parse and return APIM response

5. **Error Handling & Logging** (Days 7-8)
   - [ ] Add comprehensive error handling
   - [ ] Add structured logging (JSON format)
   - [ ] Log authentication decisions
   - [ ] Log APIM call results
   - [ ] Add metrics/counters

**Deliverables:**
- MCP Server project with token validation
- Docker image built and pushed to Container Registry
- MCP Server deployed to Container Instance or App Service
- Integration with Key Vault for secrets
- Basic logging and error handling
- Unit tests (80%+ coverage for critical paths)

**Key Decisions:**
- Use ASP.NET Core middleware for token validation
- Cache JWKS from Entra ID with 24-hour TTL
- Use structured logging (Serilog recommended)
- Implement retry logic for APIM calls (exponential backoff)

---

### Phase 3: APIM Configuration & E2E Testing (Week 4)
**Duration:** 5 days  
**Goal:** Secure APIM, integrate all components, and validate end-to-end

**Tasks:**

1. **APIM JWT Validation Policy** (Days 1-2)
   - [ ] Add `validate-jwt` policy to inbound
   - [ ] Configure audience and issuer validation
   - [ ] Add header forwarding policy
   - [ ] Test JWT validation with valid and invalid tokens
   - [ ] Configure error responses

2. **APIM Policy Configuration** (Days 2-3)
   - [ ] Add `set-header` policy for user context forwarding
   - [ ] Add request ID injection
   - [ ] Configure correlation tracing
   - [ ] Add rate limiting policy (basic)
   - [ ] Test policy execution order

3. **E2E Integration Testing** (Days 3-4)
   - [ ] Test MCP Client → MCP Server OAuth flow
   - [ ] Test MCP Server → APIM with valid token
   - [ ] Test APIM → Backend routing and response
   - [ ] Verify user context appears in backend response
   - [ ] Test error scenarios:
     - Expired token
     - Invalid token
     - Missing headers
     - APIM unreachable
   - [ ] Document test results

4. **Security Validation** (Days 4-5)
   - [ ] Verify raw token passthrough is prevented
   - [ ] Verify audience mismatch rejection
   - [ ] Verify token reuse at wrong endpoint fails
   - [ ] Test HTTPS enforcement
   - [ ] Create security validation checklist

5. **Documentation & Handoff** (Day 5)
   - [ ] Complete API documentation (Swagger/OpenAPI)
   - [ ] Document deployment procedure
   - [ ] Create troubleshooting guide
   - [ ] Create operational runbook
   - [ ] Prepare demo script

**Deliverables:**
- APIM fully configured with policies
- E2E test suite (happy path + error cases)
- Security validation report
- Operational documentation
- Demo-ready POC
- Test results and performance metrics

**Key Decisions:**
- Use APIM native policies (no custom extensions for MVP)
- Comprehensive logging at each layer
- All tests documented and repeatable

---

## 4. Resource Requirements

### Team
- **1x Cloud Architect** - Design & decisions (input: Weeks 1, 4)
- **1x Backend Engineer (C#/.NET)** - MCP Server implementation (Weeks 2-3)
- **1x DevOps/Infrastructure** - Azure provisioning, APIM, deployments (Weeks 1, 3-4)
- **1x QA/Tester** - Test planning, E2E testing (Weeks 3-4)

### Infrastructure (Azure)
- **Compute:**
  - Container Instance or App Service (MCP Server)
  - App Service (Backend)
  - APIM (Shared or Developer tier for POC)

- **Storage:**
  - Container Registry
  - Key Vault
  - (Optional) Application Insights for monitoring

- **Networking:**
  - Virtual Network (if using private endpoints)
  - Network Security Groups

- **Estimated Monthly Cost:** $50-150 (depends on APIM tier)

### Tools & Software
- Visual Studio Code or Visual Studio 2022
- .NET 8 SDK
- Azure CLI
- Docker
- Git/GitHub
- Postman or similar API testing tool

---

## 5. Risk Assessment & Mitigation

| Risk | Probability | Impact | Mitigation |
|------|-------------|--------|-----------|
| **Entra ID token issues** | Medium | High | Start early with token generation; test OAuth flow first |
| **APIM policy syntax errors** | Medium | High | Use validated policy templates; test policies in isolation |
| **Managed Identity not working** | Low | Medium | Have fallback to client secret approach |
| **Network/firewall issues** | Low | Medium | Document all IPs/hostnames; use Azure diagnostics |
| **Token caching issues** | Low | Medium | Implement JWKS refresh; monitor cache hits |
| **APIM routing issues** | Medium | Medium | Use APIM's built-in tracing to debug |
| **Docker image issues** | Low | Low | Test image locally before pushing to registry |
| **Timeline overrun** | Medium | Medium | Prioritize E2E flow; defer nice-to-haves |

**Mitigation Strategy:**
- Daily standup with team (15 min)
- Bi-weekly review with architect
- Build Phase 1 as a separate "spike" to validate approach
- Have rollback plan for each phase

---

## 6. Dependencies & Critical Path

```
Phase 1 (Setup):
├─ Azure Resources (Days 1-2) ✓
├─ Entra ID Config (Days 2-3) ✓ [depends on resources]
├─ Backend Deployment (Day 3) ✓ [depends on resources]
└─ APIM Basic Setup (Days 4-5) ✓ [depends on resources]
     ↓
Phase 2 (MCP Server):
├─ Project Setup (Days 1-2) ✓ [depends on Phase 1]
├─ JWT Validation (Days 2-3) ✓ [depends on Entra ID config]
├─ MCP Endpoint (Days 4-5) ✓ [depends on JWT validation]
├─ APIM Client (Days 6-7) ✓ [depends on project setup]
└─ Error Handling (Days 7-8) ✓
     ↓
Phase 3 (Integration & Testing):
├─ APIM JWT Policy (Days 1-2) ✓ [depends on Phase 1 & 2]
├─ APIM Policies (Days 2-3) ✓ [depends on APIM JWT policy]
├─ E2E Testing (Days 3-4) ✓ [depends on all previous]
├─ Security Validation (Days 4-5) ✓ [depends on E2E testing]
└─ Documentation (Day 5) ✓
```

**Critical Path:** Phase 1 → Phase 2 → Phase 3 (sequential)

---

## 7. Milestones & Sign-Off

| Milestone | End of Phase | Criteria | Owner |
|-----------|--------------|----------|-------|
| **Infrastructure Ready** | Phase 1 (Week 1) | All Azure resources deployed, secrets in Key Vault | DevOps |
| **JWT Validation Verified** | Phase 2 (Week 3) | Unit tests pass, token validation working, MCP Server responding | Backend Engineer |
| **E2E Flow Working** | Phase 3 (Week 4) | MCP Client → Backend full flow, user context present | QA/Backend |
| **Security Validated** | Phase 3 (Week 4) | Security test matrix passed, no token passthrough | Architect/DevOps |
| **Documentation Complete** | Phase 3 (Week 4) | Design, implementation, ops docs finalized | Architect/Engineer |

---

## 8. Acceptance Criteria

### Phase 1: Infrastructure
- [ ] All Azure resources created and accessible
- [ ] Entra ID app registrations created with proper permissions
- [ ] Backend service returns 200 OK for GET /hello
- [ ] APIM routes to backend successfully
- [ ] Key Vault contains all required secrets
- [ ] Resource IDs and URIs documented in shared location

### Phase 2: MCP Server
- [ ] MCP Server project compiles with no errors
- [ ] JWT validation succeeds for valid tokens from Entra ID
- [ ] JWT validation rejects expired, invalid, or wrong-audience tokens
- [ ] Token claims extracted correctly (sub, oid, name, groups)
- [ ] APIM client obtains app token and calls APIM successfully
- [ ] User context headers passed to APIM
- [ ] Unit test coverage ≥ 80% for critical paths
- [ ] Docker image builds and runs locally
- [ ] MCP Server deployed and responding to authenticated requests

### Phase 3: Integration & E2E
- [ ] APIM validates incoming MCP Server token
- [ ] APIM forwards user context headers to backend
- [ ] Backend response includes user context from headers
- [ ] E2E flow: MCP Client token → MCP Server validation → APIM call → Backend response successful
- [ ] Error scenarios tested and handled:
  - Expired token → 401 with refresh hint
  - Invalid signature → 401
  - Wrong audience → 401
  - Backend error → 500 passed through
- [ ] Security validation passed:
  - Raw token passthrough prevented
  - Audience mismatch rejected
  - Token reuse at wrong endpoint fails
- [ ] All documentation complete and reviewed
- [ ] Demo script runs end-to-end without manual intervention

---

## 9. Communication & Status Tracking

### Status Reporting
- **Daily:** Team standup (15 min, async or sync)
- **Weekly:** Progress review (30 min)
- **Per-Phase:** Milestone review and sign-off (1 hour)

### Communication Channels
- **Slack/Teams:** Daily updates and quick questions
- **Azure DevOps/GitHub:** Task tracking and code reviews
- **Shared Docs:** Architecture, design, implementation notes
- **Wiki:** Operational runbooks and troubleshooting

### Escalation Path
- Technical blocker: Report to architect → remediate within 24h
- Resource blocker: Report to project manager → escalate to stakeholder
- Timeline risk: Flag in weekly review → adjust scope or extend timeline

---

## 10. Post-Implementation

### Phase 3.5: Lessons Learned (After Go-Live)
- [ ] Conduct retrospective
- [ ] Document lessons learned
- [ ] Update runbooks based on operational experience
- [ ] Plan improvements for Phase 4

### Phase 4: Future Extensions (Planning)
- **OBO Flow Implementation**
  - Enable downstream delegation when backends need user-scoped tokens
  - Timeline: 2-3 weeks
  
- **Advanced Observability**
  - Full APM instrumentation
  - Distributed tracing across all components
  - Timeline: 1-2 weeks

- **Fine-Grained Authorization**
  - Policy engine integration (OPA/Cedar)
  - Role-based and attribute-based access control
  - Timeline: 3-4 weeks

---

## 11. Budget & Resource Allocation

### Time Estimate
- **Week 1 (Phase 1):** 40 hours (infrastructure + setup)
- **Week 2-3 (Phase 2):** 80 hours (MCP Server development)
- **Week 4 (Phase 3):** 40 hours (integration + testing + docs)
- **Total:** 160 hours (4 weeks, 1 FTE + supporting roles)

### Cost Estimate
| Component | Estimated Cost | Notes |
|-----------|----------------|-------|
| **Azure Compute** | $20/month | ACI + App Service |
| **Azure APIM** | $30-50/month | Developer tier |
| **Azure Storage** | $5/month | Container Registry + KV |
| **Entra ID** | $0 | Free tier sufficient |
| **Total Monthly** | $55-75 | Scales up if production |

### Resource Allocation
- Backend Engineer: 100% (Weeks 2-3), 20% (Weeks 1, 4)
- DevOps/Infrastructure: 100% (Weeks 1, 3-4), 50% (Week 2)
- QA/Tester: 50% (Week 3), 100% (Week 4)
- Architect: 20% (ongoing), 100% (Week 1, 4)

---

## 12. Approval & Sign-Off

| Role | Name | Date | Signature |
|------|------|------|-----------|
| **Project Owner** | [TBD] | 2026-04-29 | _____ |
| **Technical Architect** | [TBD] | 2026-04-29 | _____ |
| **Engineering Lead** | [TBD] | 2026-04-29 | _____ |
| **Security/Compliance** | [TBD] | 2026-04-29 | _____ |

---

**Next Step:** Proceed to IMPLEMENTATION_PLAN.md for detailed execution instructions.
