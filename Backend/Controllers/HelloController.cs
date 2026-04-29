using Microsoft.AspNetCore.Mvc;
using System;

namespace Backend.Controllers;

[ApiController]
[Route("[controller]")]
public class HelloController : ControllerBase
{
    private readonly ILogger<HelloController> _logger;

    public HelloController(ILogger<HelloController> logger)
    {
        _logger = logger;
    }

    [HttpGet]
    public IActionResult Get()
    {
        var userSub = HttpContext.Request.Headers["x-backend-user-sub"].FirstOrDefault() ?? "anonymous";
        var requestId = HttpContext.Request.Headers["x-request-id"].FirstOrDefault() ?? "unknown";

        var response = new
        {
            message = "Hello World",
            userSub = userSub,
            requestId = requestId,
            servedBy = "backend-container",
            timestamp = DateTime.UtcNow.ToString("o"),
            environment = Environment.GetEnvironmentVariable("ASPNETCORE_ENVIRONMENT") ?? "production"
        };

        _logger.LogInformation("GET /hello called by {UserSub}, RequestId: {RequestId}", userSub, requestId);
        return Ok(response);
    }
}
