// Pomelo QuickJS FFI 引擎宿主。
//
// 把 QuickJS 从 Dart isolate 线程搬到 C++ 自建的大栈原生线程（默认 16MB），
// 解决 Windows 上 worker isolate 栈空间不足导致 JS 深递归打穿进程栈的问题，
// 同时提供统一的跨线程调用协议：
//
//   Dart -> 引擎：pomelo_invoke(engineId, code, argsJson, timeoutMs, outJson)
//   引擎 -> Dart：JS 全局 call/callAsync/push，经 Native Port 投递到回调服务
//                 isolate，Dart 处理完用 pomelo_complete_call 回复。
//
// 约定（死锁规避）：
//   - 引擎线程在同步 call 上阻塞等待回复；回调服务 isolate 只做非阻塞 FFI，
//     绝不在回调处理中调用 pomelo_invoke。
//   - 所有 JS_* 调用只发生在引擎线程；pomelo_complete_call 只写槽位并通知。
//   - 超时由 JS_SetInterruptHandler 打断（JS_ThrowInterrupted 不可捕获），
//     不再依赖杀 Dart isolate。

#include "quickjs/quickjs.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#else
#include <pthread.h>
#endif

#ifdef _MSC_VER
#define POMELO_EXPORT __declspec(dllexport)
#else
#define POMELO_EXPORT __attribute__((visibility("default"))) __attribute__((used))
#endif

namespace
{

// ---------------------------------------------------------------------------
// Dart Native API DL（只需 Dart_PostCObject）
// ---------------------------------------------------------------------------

// 与 dart-sdk/include/dart_native_api.h 的 Dart_CObject 保持 ABI 一致。
typedef enum
{
    Dart_CObject_kNull = 0,
    Dart_CObject_kBool,
    Dart_CObject_kInt32,
    Dart_CObject_kInt64,
    Dart_CObject_kDouble,
    Dart_CObject_kString,
    Dart_CObject_kArray,
    Dart_CObject_kTypedData,
    Dart_CObject_kExternalTypedData,
    Dart_CObject_kSendPort,
    Dart_CObject_kCapability,
    Dart_CObject_kNativePointer,
    Dart_CObject_kUnsupported,
    Dart_CObject_kUnmodifiableExternalTypedData,
    Dart_CObject_kNumberOfTypes
} Dart_CObject_Type;

typedef struct _Dart_CObject
{
    Dart_CObject_Type type;
    union
    {
        bool as_bool;
        int32_t as_int32;
        int64_t as_int64;
        double as_double;
        const char *as_string;
        struct
        {
            int64_t id;
            int64_t origin_id;
        } as_send_port;
        struct
        {
            int64_t id;
        } as_capability;
        struct
        {
            intptr_t length;
            struct _Dart_CObject **values;
        } as_array;
        struct
        {
            int type;
            intptr_t length;
            const uint8_t *values;
        } as_typed_data;
        struct
        {
            int type;
            intptr_t length;
            uint8_t *data;
            void *peer;
            void (*callback)(void *);
        } as_external_typed_data;
        struct
        {
            intptr_t ptr;
            intptr_t size;
            void (*callback)(void *);
        } as_native_pointer;
    } value;
} Dart_CObject;

typedef struct
{
    const char *name;
    void (*function)(void);
} DartApiEntry;

typedef struct
{
    const int major;
    const int minor;
    const DartApiEntry *const functions;
} DartApi;

typedef bool (*Dart_PostCObjectFn)(int64_t port_id, Dart_CObject *message);

std::atomic<Dart_PostCObjectFn> g_post_cobject{nullptr};

bool postString(int64_t port, const std::string &text)
{
    if (port == 0)
        return false;
    Dart_PostCObjectFn fn = g_post_cobject.load();
    if (!fn)
        return false;
    Dart_CObject obj;
    std::memset(&obj, 0, sizeof(obj));
    obj.type = Dart_CObject_kString;
    obj.value.as_string = text.c_str();
    return fn((int64_t)port, &obj);
}

int64_t nowMs()
{
    using namespace std::chrono;
    return duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
}

std::string jsonEscape(const std::string &s)
{
    std::string out;
    out.reserve(s.size() + 8);
    out.push_back('"');
    for (unsigned char c : s)
    {
        switch (c)
        {
        case '"':
            out += "\\\"";
            break;
        case '\\':
            out += "\\\\";
            break;
        case '\n':
            out += "\\n";
            break;
        case '\r':
            out += "\\r";
            break;
        case '\t':
            out += "\\t";
            break;
        case '\b':
            out += "\\b";
            break;
        case '\f':
            out += "\\f";
            break;
        default:
            if (c < 0x20)
            {
                char buf[8];
                std::snprintf(buf, sizeof(buf), "\\u%04x", (unsigned)c);
                out += buf;
            }
            else
            {
                out.push_back((char)c);
            }
        }
    }
    out.push_back('"');
    return out;
}

std::string errorEnvelope(const std::string &code, const std::string &message,
                          const std::string &stack = std::string())
{
    std::string out = "{\"ok\":false,\"error\":{\"message\":";
    out += jsonEscape(message);
    if (!code.empty())
    {
        out += ",\"code\":";
        out += jsonEscape(code);
    }
    if (!stack.empty())
    {
        out += ",\"stack\":";
        out += jsonEscape(stack);
    }
    out += "}}";
    return out;
}

// ---------------------------------------------------------------------------
// 引擎结构
// ---------------------------------------------------------------------------

struct PendingCall
{
    int64_t id = 0;
    bool isAsync = false;
    bool done = false;
    std::string response;
    JSValue resolve;
    JSValue reject;
    std::mutex m;
    std::condition_variable cv;
};

struct TimerEntry
{
    int64_t due = 0;
    JSValue fn;
};

struct InvokeTask
{
    std::string code;
    std::string argsJson;
    int64_t timeoutMs = 30000;
    std::mutex m;
    std::condition_variable cv;
    bool done = false;
    std::string outJson;
};

struct Task
{
    enum Type
    {
        Invoke,
        Destroy,
    } type = Invoke;
    std::shared_ptr<InvokeTask> invoke;
};

struct Engine
{
    int32_t id = 0;
    std::string pluginId;
    int64_t bridgePort = 0;
    int64_t pushPort = 0;
    size_t stackSize = 16 * 1024 * 1024;
    size_t memoryLimit = 0;

    std::mutex m;
    std::condition_variable cv;
    std::deque<Task> tasks;
    std::atomic<bool> stopping{false};
    std::atomic<bool> cancel{false};
    std::atomic<int64_t> deadlineMs{0};

    bool ready = false;
    bool initFailed = false;
    std::string initError;

    std::mutex pendingMutex;
    std::unordered_map<int64_t, std::shared_ptr<PendingCall>> pending;
    std::deque<int64_t> completedAsync;
    int64_t nextCallId = 1;

    // 以下字段只在引擎线程访问
    JSRuntime *rt = nullptr;
    JSContext *ctx = nullptr;
    std::map<int64_t, TimerEntry> timers;
    int64_t nextTimerId = 1;
    int64_t nextTimerDue = 0;

#ifdef _WIN32
    HANDLE threadHandle = nullptr;
#else
    pthread_t threadId{};
    bool threadStarted = false;
#endif

    ~Engine()
    {
        // JS 资源应在引擎线程清理；这里只兜底避免误留。
    }

    static void *threadEntry(void *arg)
    {
        static_cast<Engine *>(arg)->run();
        return nullptr;
    }

#ifdef _WIN32
    // CreateThread 要求 DWORD WINAPI(LPVOID)，与 pthread 的 void*(void*) 签名不同，
    // 这里做一层薄适配，线程体仍复用 threadEntry。
    static DWORD WINAPI win32ThreadEntry(LPVOID arg)
    {
        threadEntry(arg);
        return 0;
    }
#endif

    static int interruptHandler(JSRuntime *rt, void *opaque)
    {
        (void)rt;
        auto *e = static_cast<Engine *>(opaque);
        if (!e)
            return 0;
        if (e->stopping.load() || e->cancel.load())
            return 1;
        int64_t deadline = e->deadlineMs.load();
        if (deadline > 0 && nowMs() > deadline)
            return 1;
        return 0;
    }

    static void promiseRejectionTracker(JSContext *ctx, JSValueConst promise,
                                        JSValueConst reason, bool is_handled,
                                        void *opaque)
    {
        (void)promise;
        if (is_handled)
            return;
        auto *e = static_cast<Engine *>(opaque);
        if (!e)
            return;
        std::string msg;
        const char *s = JS_ToCString(ctx, reason);
        if (s)
        {
            msg = s;
            JS_FreeCString(ctx, s);
        }
        std::string payload = "{\"type\":\"promiseRejection\",\"payload\":{\"message\":" +
                              jsonEscape(msg) + "}}";
        postString(e->pushPort, payload);
    }

    static JSValue jsCall(JSContext *ctx, JSValueConst this_val, int argc,
                          JSValueConst *argv)
    {
        (void)this_val;
        auto *e = static_cast<Engine *>(JS_GetContextOpaque(ctx));
        if (!e)
            return JS_ThrowInternalError(ctx, "engine not found");
        if (argc < 1)
            return JS_ThrowTypeError(ctx, "call requires request");
        const char *raw = JS_ToCString(ctx, argv[0]);
        std::string request = raw ? raw : "";
        if (raw)
            JS_FreeCString(ctx, raw);

        auto pc = std::make_shared<PendingCall>();
        pc->isAsync = false;
        int64_t callId = 0;
        {
            std::lock_guard<std::mutex> lk(e->pendingMutex);
            callId = e->nextCallId++;
            pc->id = callId;
            e->pending[callId] = pc;
        }
        std::string msg = "{\"kind\":\"call\",\"engineId\":" + std::to_string(e->id) +
                          ",\"callId\":" + std::to_string(callId) +
                          ",\"request\":" + jsonEscape(request) + "}";
        bool posted = postString(e->bridgePort, msg);
        std::string response;
        if (!posted)
        {
            response = errorEnvelope("BRIDGE_UNAVAILABLE", "回调服务不可用");
        }
        else
        {
            std::unique_lock<std::mutex> lk(pc->m);
            int64_t deadline = e->deadlineMs.load();
            if (deadline <= 0)
                deadline = nowMs() + 30000;
            while (!pc->done)
            {
                if (e->stopping.load() || e->cancel.load())
                    break;
                int64_t now = nowMs();
                if (now >= deadline)
                    break;
                int64_t waitMs = std::min<int64_t>(deadline - now, 20);
                pc->cv.wait_for(lk, std::chrono::milliseconds(waitMs));
            }
            if (pc->done)
            {
                response = pc->response;
            }
            else if (e->stopping.load() || e->cancel.load())
            {
                response = errorEnvelope("INTERRUPTED", "引擎已中断");
            }
            else
            {
                response = errorEnvelope("TIMEOUT", "桥接调用超时");
            }
        }
        {
            std::lock_guard<std::mutex> lk(e->pendingMutex);
            e->pending.erase(callId);
        }
        return JS_NewString(ctx, response.c_str());
    }

    static JSValue jsCallAsync(JSContext *ctx, JSValueConst this_val, int argc,
                               JSValueConst *argv)
    {
        (void)this_val;
        auto *e = static_cast<Engine *>(JS_GetContextOpaque(ctx));
        if (!e)
            return JS_ThrowInternalError(ctx, "engine not found");
        if (argc < 1)
            return JS_ThrowTypeError(ctx, "callAsync requires request");
        const char *raw = JS_ToCString(ctx, argv[0]);
        std::string request = raw ? raw : "";
        if (raw)
            JS_FreeCString(ctx, raw);

        JSValue resolving[2];
        JSValue promise = JS_NewPromiseCapability(ctx, resolving);
        if (JS_IsException(promise))
            return promise;

        auto pc = std::make_shared<PendingCall>();
        pc->isAsync = true;
        pc->resolve = resolving[0];
        pc->reject = resolving[1];
        int64_t callId = 0;
        {
            std::lock_guard<std::mutex> lk(e->pendingMutex);
            callId = e->nextCallId++;
            pc->id = callId;
            e->pending[callId] = pc;
        }
        std::string msg = "{\"kind\":\"call\",\"engineId\":" + std::to_string(e->id) +
                          ",\"callId\":" + std::to_string(callId) +
                          ",\"request\":" + jsonEscape(request) + "}";
        if (!postString(e->bridgePort, msg))
        {
            {
                std::lock_guard<std::mutex> lk(e->pendingMutex);
                e->pending.erase(callId);
            }
            JSValue err = JS_NewError(ctx);
            JS_SetPropertyStr(ctx, err, "message",
                              JS_NewString(ctx, "回调服务不可用"));
            JSValue args[1] = {err};
            JSValue ret = JS_Call(ctx, pc->reject, JS_UNDEFINED, 1, args);
            JS_FreeValue(ctx, ret);
            JS_FreeValue(ctx, err);
            JS_FreeValue(ctx, pc->resolve);
            JS_FreeValue(ctx, pc->reject);
        }
        return promise;
    }

    static JSValue jsPush(JSContext *ctx, JSValueConst this_val, int argc,
                          JSValueConst *argv)
    {
        (void)this_val;
        auto *e = static_cast<Engine *>(JS_GetContextOpaque(ctx));
        if (!e || argc < 1)
            return JS_UNDEFINED;
        const char *raw = JS_ToCString(ctx, argv[0]);
        if (raw)
        {
            postString(e->pushPort, std::string(raw));
            JS_FreeCString(ctx, raw);
        }
        return JS_UNDEFINED;
    }

    static JSValue jsSetTimeout(JSContext *ctx, JSValueConst this_val, int argc,
                                JSValueConst *argv)
    {
        (void)this_val;
        auto *e = static_cast<Engine *>(JS_GetContextOpaque(ctx));
        if (!e || argc < 1 || !JS_IsFunction(ctx, argv[0]))
            return JS_UNDEFINED;
        double delay = 0;
        if (argc > 1)
            JS_ToFloat64(ctx, &delay, argv[1]);
        if (delay < 0)
            delay = 0;
        int64_t due = nowMs() + (int64_t)delay;
        TimerEntry entry;
        entry.due = due;
        entry.fn = JS_DupValue(ctx, argv[0]);
        int64_t id;
        {
            std::lock_guard<std::mutex> lk(e->m);
            id = e->nextTimerId++;
            e->timers[id] = entry;
            if (e->nextTimerDue == 0 || due < e->nextTimerDue)
                e->nextTimerDue = due;
        }
        e->cv.notify_all();
        return JS_NewInt64(ctx, id);
    }

    static JSValue jsClearTimeout(JSContext *ctx, JSValueConst this_val, int argc,
                                  JSValueConst *argv)
    {
        (void)this_val;
        auto *e = static_cast<Engine *>(JS_GetContextOpaque(ctx));
        if (!e || argc < 1)
            return JS_UNDEFINED;
        int64_t id = 0;
        JS_ToInt64(ctx, &id, argv[0]);
        JSValue fn = JS_UNDEFINED;
        bool found = false;
        {
            std::lock_guard<std::mutex> lk(e->m);
            auto it = e->timers.find(id);
            if (it != e->timers.end())
            {
                fn = it->second.fn;
                e->timers.erase(it);
                found = true;
                e->recomputeNextTimerDueLocked();
            }
        }
        if (found)
            JS_FreeValue(ctx, fn);
        return JS_UNDEFINED;
    }

    void recomputeNextTimerDueLocked()
    {
        int64_t next = 0;
        for (const auto &kv : timers)
        {
            if (next == 0 || kv.second.due < next)
                next = kv.second.due;
        }
        nextTimerDue = next;
    }

    void drainJobs()
    {
        if (!rt)
            return;
        JS_UpdateStackTop(rt);
        for (int i = 0; i < 10000; i++)
        {
            JSContext *jctx = nullptr;
            int ret = JS_ExecutePendingJob(rt, &jctx);
            if (ret <= 0)
            {
                if (ret < 0)
                {
                    JSContext *ectx = jctx ? jctx : ctx;
                    if (ectx)
                    {
                        JSValue exc = JS_GetException(ectx);
                        JS_FreeValue(ectx, exc);
                    }
                }
                break;
            }
        }
    }

    static std::string propString(JSContext *ctx, JSValueConst obj, const char *name)
    {
        JSValue v = JS_GetPropertyStr(ctx, obj, name);
        if (JS_IsException(v))
        {
            JSValue exc = JS_GetException(ctx);
            JS_FreeValue(ctx, exc);
            return std::string();
        }
        if (JS_IsUndefined(v) || JS_IsNull(v))
        {
            JS_FreeValue(ctx, v);
            return std::string();
        }
        const char *s = JS_ToCString(ctx, v);
        std::string out = s ? s : "";
        if (s)
            JS_FreeCString(ctx, s);
        JS_FreeValue(ctx, v);
        return out;
    }

    std::string errorFromException(JSContext *c, JSValueConst exc)
    {
        std::string message;
        std::string code;
        std::string stack;
        if (JS_IsObject(exc))
        {
            message = propString(c, exc, "message");
            code = propString(c, exc, "code");
            stack = propString(c, exc, "stack");
            if (message.empty())
            {
                std::string name = propString(c, exc, "name");
                if (!name.empty())
                    message = name;
            }
        }
        if (message.empty())
        {
            const char *s = JS_ToCString(c, exc);
            if (s)
            {
                message = s;
                JS_FreeCString(c, s);
            }
        }
        bool timedOut = stopping.load() || cancel.load() ||
                        (deadlineMs.load() > 0 && nowMs() > deadlineMs.load());
        if (timedOut && (message.find("interrupt") != std::string::npos ||
                         message == "interrupted"))
        {
            code = "TIMEOUT";
            message = "调用超时";
        }
        else if (message == "interrupted")
        {
            code = "INTERRUPTED";
        }
        return errorEnvelope(code, message.empty() ? "JS 执行失败" : message, stack);
    }

    std::string successFromValue(JSContext *c, JSValueConst val)
    {
        if (JS_IsUndefined(val))
            return "{\"ok\":true}";
        JSValue json = JS_JSONStringify(c, val, JS_UNDEFINED, JS_UNDEFINED);
        if (JS_IsException(json))
        {
            JSValue exc = JS_GetException(c);
            std::string err = errorFromException(c, exc);
            JS_FreeValue(c, exc);
            return err;
        }
        if (JS_IsUndefined(json))
        {
            JS_FreeValue(c, json);
            return "{\"ok\":true}";
        }
        const char *s = JS_ToCString(c, json);
        std::string out = "{\"ok\":true,\"value\":";
        if (s)
        {
            out += s;
            JS_FreeCString(c, s);
        }
        else
        {
            out += "null";
        }
        out += "}";
        JS_FreeValue(c, json);
        return out;
    }

    void processAsyncCompletions()
    {
        std::deque<int64_t> ids;
        {
            std::lock_guard<std::mutex> lk(pendingMutex);
            ids.swap(completedAsync);
        }
        if (ids.empty() || !ctx)
            return;
        for (int64_t id : ids)
        {
            std::shared_ptr<PendingCall> pc;
            {
                std::lock_guard<std::mutex> lk(pendingMutex);
                auto it = pending.find(id);
                if (it != pending.end())
                {
                    pc = it->second;
                    pending.erase(it);
                }
            }
            if (!pc)
                continue;
            JSValue resp = JS_ParseJSON(ctx, pc->response.c_str(), pc->response.size(),
                                        "<bridge>");
            if (!JS_IsException(resp) && JS_IsObject(resp))
            {
                // callAsync 与同步 call 共用同一个响应信封 {ok, data|error}。
                JSValue args[1] = {resp};
                JSValue ret = JS_Call(ctx, pc->resolve, JS_UNDEFINED, 1, args);
                if (JS_IsException(ret))
                {
                    JSValue exc = JS_GetException(ctx);
                    JS_FreeValue(ctx, exc);
                }
                JS_FreeValue(ctx, ret);
            }
            else
            {
                JSValue err;
                if (JS_IsException(resp))
                {
                    err = JS_GetException(ctx);
                }
                else
                {
                    err = JS_NewError(ctx);
                    JS_SetPropertyStr(ctx, err, "message",
                                      JS_NewString(ctx, "桥接响应非法"));
                }
                JSValue args[1] = {err};
                JSValue ret = JS_Call(ctx, pc->reject, JS_UNDEFINED, 1, args);
                if (JS_IsException(ret))
                {
                    JSValue exc = JS_GetException(ctx);
                    JS_FreeValue(ctx, exc);
                }
                JS_FreeValue(ctx, ret);
                JS_FreeValue(ctx, err);
            }
            JS_FreeValue(ctx, resp);
            JS_FreeValue(ctx, pc->resolve);
            JS_FreeValue(ctx, pc->reject);
        }
        drainJobs();
    }

    void processTimers()
    {
        if (!ctx)
            return;
        std::vector<std::pair<int64_t, JSValue>> due;
        {
            std::lock_guard<std::mutex> lk(m);
            int64_t now = nowMs();
            for (auto it = timers.begin(); it != timers.end();)
            {
                if (it->second.due <= now)
                {
                    due.emplace_back(it->first, it->second.fn);
                    it = timers.erase(it);
                }
                else
                {
                    ++it;
                }
            }
            recomputeNextTimerDueLocked();
        }
        if (due.empty())
            return;
        for (auto &item : due)
        {
            JSValue ret = JS_Call(ctx, item.second, JS_UNDEFINED, 0, nullptr);
            if (JS_IsException(ret))
            {
                JSValue exc = JS_GetException(ctx);
                JS_FreeValue(ctx, exc);
            }
            JS_FreeValue(ctx, ret);
            JS_FreeValue(ctx, item.second);
        }
        drainJobs();
    }

    void finishInvoke(const std::shared_ptr<InvokeTask> &task, const std::string &out)
    {
        {
            std::lock_guard<std::mutex> lk(task->m);
            task->outJson = out;
            task->done = true;
        }
        task->cv.notify_all();
    }

    void runInvoke(const std::shared_ptr<InvokeTask> &task)
    {
        if (!ctx)
        {
            finishInvoke(task, errorEnvelope("ENGINE", "引擎未初始化"));
            return;
        }
        int64_t timeout = task->timeoutMs > 0 ? task->timeoutMs : 30000;
        int64_t deadline = nowMs() + timeout;
        deadlineMs.store(deadline);
        cancel.store(false);
        JS_UpdateStackTop(rt);

        // 注入 __pomelo_args（JSON.parse 后的参数），供调用代码读取。
        JSValue global = JS_GetGlobalObject(ctx);
        JSValue argsVal = JS_UNDEFINED;
        if (!task->argsJson.empty())
        {
            argsVal = JS_ParseJSON(ctx, task->argsJson.c_str(), task->argsJson.size(),
                                   "<args>");
            if (JS_IsException(argsVal))
            {
                JSValue exc = JS_GetException(ctx);
                std::string err = errorFromException(ctx, exc);
                JS_FreeValue(ctx, exc);
                JS_FreeValue(ctx, global);
                deadlineMs.store(0);
                finishInvoke(task, err);
                return;
            }
        }
        JS_SetPropertyStr(ctx, global, "__pomelo_args", argsVal);
        JS_FreeValue(ctx, global);

        JSValue val = JS_Eval(ctx, task->code.c_str(), task->code.size(), "<eval>",
                              JS_EVAL_TYPE_GLOBAL);

        // 如果返回 Promise，驱动事件循环直到 settle / 超时。
        if (!JS_IsException(val) && JS_IsPromise(val))
        {
            while (JS_PromiseState(ctx, val) == JS_PROMISE_PENDING)
            {
                processAsyncCompletions();
                processTimers();
                drainJobs();
                if (JS_PromiseState(ctx, val) != JS_PROMISE_PENDING)
                    break;
                if (stopping.load() || cancel.load() || nowMs() >= deadline)
                    break;
                std::unique_lock<std::mutex> lk(m);
                cv.wait_for(lk, std::chrono::milliseconds(5));
            }
            JSPromiseStateEnum state = JS_PromiseState(ctx, val);
            if (state == JS_PROMISE_FULFILLED)
            {
                JSValue res = JS_PromiseResult(ctx, val);
                JS_FreeValue(ctx, val);
                val = res;
            }
            else if (state == JS_PROMISE_REJECTED)
            {
                JSValue res = JS_PromiseResult(ctx, val);
                JS_FreeValue(ctx, val);
                val = JS_Throw(ctx, res);
            }
            else
            {
                JS_FreeValue(ctx, val);
                deadlineMs.store(0);
                cancel.store(false);
                finishInvoke(task, errorEnvelope("TIMEOUT", "调用超时"));
                return;
            }
        }

        // 非 Promise 结果也推进一轮微任务 / 定时器 / 异步回调，保证旧轮询路径可用。
        processAsyncCompletions();
        processTimers();
        drainJobs();

        std::string out;
        if (JS_IsException(val))
        {
            JSValue exc = JS_GetException(ctx);
            out = errorFromException(ctx, exc);
            JS_FreeValue(ctx, exc);
        }
        else
        {
            out = successFromValue(ctx, val);
        }
        JS_FreeValue(ctx, val);
        deadlineMs.store(0);
        cancel.store(false);
        finishInvoke(task, out);
    }

    void initRuntime()
    {
        rt = JS_NewRuntime();
        if (!rt)
        {
            initFailed = true;
            initError = "JS_NewRuntime failed";
            return;
        }
        const size_t margin = 1024 * 1024;
        if (stackSize > margin)
        {
            JS_SetMaxStackSize(rt, stackSize - margin);
        }
        if (memoryLimit > 0)
        {
            JS_SetMemoryLimit(rt, memoryLimit);
        }
        JS_SetInterruptHandler(rt, &Engine::interruptHandler, this);
        JS_SetHostPromiseRejectionTracker(rt, &Engine::promiseRejectionTracker, this);

        ctx = JS_NewContext(rt);
        if (!ctx)
        {
            initFailed = true;
            initError = "JS_NewContext failed";
            return;
        }
        JS_SetContextOpaque(ctx, this);

        JSValue global = JS_GetGlobalObject(ctx);
        JS_SetPropertyStr(ctx, global, "__pomelo_call",
                          JS_NewCFunction(ctx, &Engine::jsCall, "__pomelo_call", 1));
        JS_SetPropertyStr(ctx, global, "__pomelo_call_async",
                          JS_NewCFunction(ctx, &Engine::jsCallAsync,
                                          "__pomelo_call_async", 1));
        JS_SetPropertyStr(ctx, global, "__pomelo_push",
                          JS_NewCFunction(ctx, &Engine::jsPush, "__pomelo_push", 1));
        JS_SetPropertyStr(ctx, global, "__pomelo_set_timeout",
                          JS_NewCFunction(ctx, &Engine::jsSetTimeout,
                                          "__pomelo_set_timeout", 2));
        JS_SetPropertyStr(ctx, global, "__pomelo_clear_timeout",
                          JS_NewCFunction(ctx, &Engine::jsClearTimeout,
                                          "__pomelo_clear_timeout", 1));
        JS_FreeValue(ctx, global);

        static const char *kBootstrap = R"JS(
(function () {
  globalThis.call = function (req) {
    return JSON.parse(__pomelo_call(JSON.stringify(req)));
  };
  globalThis.callAsync = function (req) {
    return __pomelo_call_async(JSON.stringify(req));
  };
  globalThis.__pomelo_call_data = function (target, op, args) {
    var res = globalThis.call({ target: target, op: op, args: args });
    if (!res || res.ok !== true) {
      var err = (res && res.error) || {};
      var e = new Error(err.message || (op + ' failed'));
      if (err.code) e.code = err.code;
      throw e;
    }
    return res.data;
  };
  globalThis.push = function (type, payload) {
    try {
      __pomelo_push(JSON.stringify({ type: String(type), payload: payload }));
    } catch (e) {}
  };
  function __stringifyArg(v) {
    if (typeof v === 'string') return v;
    if (v && v.stack) return v.stack;
    try { return JSON.stringify(v); } catch (e) { return String(v); }
  }
  function __emitLog(level, args) {
    var parts = [];
    for (var i = 0; i < args.length; i++) parts.push(__stringifyArg(args[i]));
    push('log', { tag: 'plugin', level: level, message: parts.join(' ') });
  }
  globalThis.console = {
    log: function () { __emitLog('info', arguments); },
    info: function () { __emitLog('info', arguments); },
    warn: function () { __emitLog('warn', arguments); },
    error: function () { __emitLog('error', arguments); }
  };
  globalThis.setTimeout = function (fn, delay) {
    return __pomelo_set_timeout(fn, Number(delay) || 0);
  };
  globalThis.clearTimeout = function (id) {
    __pomelo_clear_timeout(Number(id) || 0);
  };
})();
)JS";
        JSValue boot = JS_Eval(ctx, kBootstrap, std::strlen(kBootstrap), "<bootstrap>",
                               JS_EVAL_TYPE_GLOBAL);
        if (JS_IsException(boot))
        {
            JSValue exc = JS_GetException(ctx);
            initFailed = true;
            initError = errorFromException(ctx, exc);
            JS_FreeValue(ctx, exc);
            JS_FreeValue(ctx, boot);
            return;
        }
        JS_FreeValue(ctx, boot);
    }

    void cleanupRuntime()
    {
        if (!ctx)
            return;
        // 释放所有 pending 回调槽位与定时器
        std::vector<std::shared_ptr<PendingCall>> leftover;
        {
            std::lock_guard<std::mutex> lk(pendingMutex);
            for (auto &kv : pending)
                leftover.push_back(kv.second);
            pending.clear();
            completedAsync.clear();
        }
        for (auto &pc : leftover)
        {
            if (pc->isAsync)
            {
                JS_FreeValue(ctx, pc->resolve);
                JS_FreeValue(ctx, pc->reject);
            }
        }
        {
            std::lock_guard<std::mutex> lk(m);
            for (auto &kv : timers)
                JS_FreeValue(ctx, kv.second.fn);
            timers.clear();
            nextTimerDue = 0;
        }
        JS_FreeContext(ctx);
        ctx = nullptr;
        if (rt)
        {
            JS_FreeRuntime(rt);
            rt = nullptr;
        }
    }

    void run()
    {
        initRuntime();
        {
            std::lock_guard<std::mutex> lk(m);
            ready = true;
        }
        cv.notify_all();

        while (true)
        {
            Task task;
            bool hasTask = false;
            bool shouldExit = false;
            {
                std::unique_lock<std::mutex> lk(m);
                while (true)
                {
                    if (!tasks.empty())
                    {
                        task = std::move(tasks.front());
                        tasks.pop_front();
                        hasTask = true;
                        break;
                    }
                    if (stopping.load())
                    {
                        shouldExit = true;
                        break;
                    }
                    // 有待处理的异步回调或到期的定时器时不要阻塞。
                    {
                        bool hasCompletion = false;
                        {
                            std::lock_guard<std::mutex> plk(pendingMutex);
                            hasCompletion = !completedAsync.empty();
                        }
                        int64_t now = nowMs();
                        if (hasCompletion || (nextTimerDue > 0 && nextTimerDue <= now))
                            break;
                    }
                    if (nextTimerDue > 0)
                    {
                        int64_t waitMs = std::min<int64_t>(nextTimerDue - nowMs(), 100);
                        if (waitMs < 0)
                            waitMs = 0;
                        cv.wait_for(lk, std::chrono::milliseconds(waitMs));
                    }
                    else
                    {
                        cv.wait_for(lk, std::chrono::milliseconds(100));
                    }
                }
            }

            if (shouldExit)
                break;

            processAsyncCompletions();
            processTimers();

            if (hasTask)
            {
                if (task.type == Task::Destroy)
                    break;
                if (task.type == Task::Invoke && task.invoke)
                    runInvoke(task.invoke);
            }
            if (stopping.load())
                break;
        }

        // 唤醒所有还在等结果的 invoke（销毁时兜底）。
        {
            std::deque<Task> leftover;
            {
                std::lock_guard<std::mutex> lk(m);
                leftover.swap(tasks);
            }
            for (auto &t : leftover)
            {
                if (t.type == Task::Invoke && t.invoke)
                    finishInvoke(t.invoke, errorEnvelope("ENGINE_DESTROYED", "引擎已销毁"));
            }
        }
        cleanupRuntime();
        cv.notify_all();
    }
};

std::mutex g_registryMutex;
std::unordered_map<int32_t, std::shared_ptr<Engine>> g_engines;
int32_t g_nextEngineId = 1;

std::shared_ptr<Engine> findEngine(int32_t id)
{
    std::lock_guard<std::mutex> lk(g_registryMutex);
    auto it = g_engines.find(id);
    return it == g_engines.end() ? nullptr : it->second;
}

// 极简 JSON 数值/字符串读取，只用于我们自己生成的 config JSON。
bool extractInt(const std::string &json, const std::string &key, int64_t &out)
{
    std::string needle = "\"" + key + "\"";
    size_t pos = json.find(needle);
    if (pos == std::string::npos)
        return false;
    pos = json.find(':', pos + needle.size());
    if (pos == std::string::npos)
        return false;
    pos++;
    while (pos < json.size() && (json[pos] == ' ' || json[pos] == '\t'))
        pos++;
    char *end = nullptr;
    long long v = std::strtoll(json.c_str() + pos, &end, 10);
    if (end == json.c_str() + pos)
        return false;
    out = (int64_t)v;
    return true;
}

} // namespace

// ---------------------------------------------------------------------------
// 对外 C API
// ---------------------------------------------------------------------------

extern "C"
{

    POMELO_EXPORT int32_t pomelo_init_dart_api(void *apiDlData)
    {
        if (!apiDlData)
            return -1;
        const DartApi *api = static_cast<const DartApi *>(apiDlData);
        if (api->major != 2)
            return -2;
        Dart_PostCObjectFn found = nullptr;
        for (const DartApiEntry *e = api->functions; e && e->name; ++e)
        {
            if (std::strcmp(e->name, "Dart_PostCObject") == 0)
            {
                found = reinterpret_cast<Dart_PostCObjectFn>(e->function);
                break;
            }
        }
        if (!found)
            return -3;
        g_post_cobject.store(found);
        return 0;
    }

    POMELO_EXPORT int32_t pomelo_engine_create(const char *pluginId,
                                               const char *configJson)
    {
        auto engine = std::make_shared<Engine>();
        engine->pluginId = pluginId ? pluginId : "";
        std::string cfg = configJson ? configJson : "{}";
        int64_t v = 0;
        if (extractInt(cfg, "stackSize", v) && v > 0)
            engine->stackSize = (size_t)v;
        if (extractInt(cfg, "memoryLimit", v) && v > 0)
            engine->memoryLimit = (size_t)v;
        if (extractInt(cfg, "bridgePort", v))
            engine->bridgePort = v;
        if (extractInt(cfg, "pushPort", v))
            engine->pushPort = v;

        int32_t id = 0;
        {
            std::lock_guard<std::mutex> lk(g_registryMutex);
            id = g_nextEngineId++;
            if (g_nextEngineId <= 0)
                g_nextEngineId = 1;
            engine->id = id;
            g_engines[id] = engine;
        }

#ifdef _WIN32
        SIZE_T stackBytes = engine->stackSize;
        HANDLE handle = CreateThread(nullptr, stackBytes, &Engine::win32ThreadEntry,
                                     engine.get(), STACK_SIZE_PARAM_IS_A_RESERVATION,
                                     nullptr);
        if (!handle && stackBytes > 8 * 1024 * 1024)
        {
            engine->stackSize = 8 * 1024 * 1024;
            handle = CreateThread(nullptr, engine->stackSize, &Engine::win32ThreadEntry,
                                  engine.get(), STACK_SIZE_PARAM_IS_A_RESERVATION,
                                  nullptr);
        }
        if (!handle)
        {
            std::lock_guard<std::mutex> lk(g_registryMutex);
            g_engines.erase(id);
            return -1;
        }
        engine->threadHandle = handle;
#else
        bool started = false;
        size_t want = engine->stackSize;
        const size_t candidates[] = {want, 8 * 1024 * 1024, 4 * 1024 * 1024};
        for (size_t stackBytes : candidates)
        {
            if (stackBytes == 0)
                continue;
#ifdef PTHREAD_STACK_MIN
            if (stackBytes < (size_t)PTHREAD_STACK_MIN)
                stackBytes = (size_t)PTHREAD_STACK_MIN;
#endif
            pthread_attr_t attr;
            if (pthread_attr_init(&attr) != 0)
                continue;
            pthread_attr_setguardsize(&attr, 64 * 1024);
            int rc = pthread_attr_setstacksize(&attr, stackBytes);
            if (rc == 0)
            {
                rc = pthread_create(&engine->threadId, &attr, &Engine::threadEntry,
                                    engine.get());
            }
            pthread_attr_destroy(&attr);
            if (rc == 0)
            {
                engine->stackSize = stackBytes;
                engine->threadStarted = true;
                started = true;
                break;
            }
        }
        // 不再回退到 pthread 默认小栈：那会让 JS 与原生线程共享 1~2MB 栈，
        // 深递归重新打穿进程栈。显式设置大栈失败时宁可创建失败，由上层报错。
        if (!started)
        {
            std::lock_guard<std::mutex> lk(g_registryMutex);
            g_engines.erase(id);
            return -1;
        }
#endif

        {
            std::unique_lock<std::mutex> lk(engine->m);
            engine->cv.wait(lk, [&] { return engine->ready; });
            if (engine->initFailed)
            {
                lk.unlock();
                engine->stopping.store(true);
                engine->cv.notify_all();
#ifdef _WIN32
                WaitForSingleObject(engine->threadHandle, INFINITE);
                CloseHandle(engine->threadHandle);
                engine->threadHandle = nullptr;
#else
                if (engine->threadStarted)
                    pthread_join(engine->threadId, nullptr);
                engine->threadStarted = false;
#endif
                std::lock_guard<std::mutex> reg(g_registryMutex);
                g_engines.erase(id);
                return -2;
            }
        }
        return id;
    }

    POMELO_EXPORT void pomelo_engine_destroy(int32_t engineId)
    {
        std::shared_ptr<Engine> engine;
        {
            std::lock_guard<std::mutex> lk(g_registryMutex);
            auto it = g_engines.find(engineId);
            if (it == g_engines.end())
                return;
            engine = it->second;
            g_engines.erase(it);
        }
        engine->stopping.store(true);
        engine->cancel.store(true);
        {
            std::lock_guard<std::mutex> lk(engine->m);
            Task t;
            t.type = Task::Destroy;
            engine->tasks.push_back(std::move(t));
        }
        engine->cv.notify_all();
#ifdef _WIN32
        if (engine->threadHandle)
        {
            WaitForSingleObject(engine->threadHandle, INFINITE);
            CloseHandle(engine->threadHandle);
            engine->threadHandle = nullptr;
        }
#else
        if (engine->threadStarted)
        {
            pthread_join(engine->threadId, nullptr);
            engine->threadStarted = false;
        }
#endif
    }

    POMELO_EXPORT void pomelo_interrupt(int32_t engineId)
    {
        auto engine = findEngine(engineId);
        if (!engine)
            return;
        engine->cancel.store(true);
        engine->cv.notify_all();
        // 同步 call 等待在各自 PendingCall 的 cv 上，由等待循环的 20ms 超时唤醒。
    }

    POMELO_EXPORT int32_t pomelo_invoke(int32_t engineId, const char *code,
                                        const char *argsJson, int32_t timeoutMs,
                                        char **outJson)
    {
        if (outJson)
            *outJson = nullptr;
        auto engine = findEngine(engineId);
        if (!engine)
            return -1;
        if (engine->stopping.load())
            return -2;

        auto task = std::make_shared<InvokeTask>();
        task->code = code ? code : "";
        task->argsJson = argsJson ? argsJson : "";
        task->timeoutMs = timeoutMs > 0 ? timeoutMs : 30000;
        {
            std::lock_guard<std::mutex> lk(engine->m);
            if (engine->stopping.load())
                return -2;
            Task t;
            t.type = Task::Invoke;
            t.invoke = task;
            engine->tasks.push_back(std::move(t));
        }
        engine->cv.notify_all();

        std::unique_lock<std::mutex> lk(task->m);
        task->cv.wait(lk, [&] { return task->done; });
        lk.unlock();

        if (outJson)
        {
            *outJson = static_cast<char *>(std::malloc(task->outJson.size() + 1));
            if (*outJson)
            {
                std::memcpy(*outJson, task->outJson.data(), task->outJson.size());
                (*outJson)[task->outJson.size()] = '\0';
            }
        }
        return 0;
    }

    POMELO_EXPORT void pomelo_free_string(char *s)
    {
        if (s)
            std::free(s);
    }

    POMELO_EXPORT void pomelo_complete_call(int32_t engineId, int64_t callId,
                                            const char *responseJson)
    {
        auto engine = findEngine(engineId);
        if (!engine)
            return;
        std::shared_ptr<PendingCall> pc;
        bool isAsync = false;
        {
            std::lock_guard<std::mutex> lk(engine->pendingMutex);
            auto it = engine->pending.find(callId);
            if (it == engine->pending.end())
                return;
            pc = it->second;
            isAsync = pc->isAsync;
            if (!isAsync)
            {
                // 同步调用：写入回复并唤醒引擎线程上的等待者。
                std::lock_guard<std::mutex> pclk(pc->m);
                pc->response = responseJson ? responseJson : "{\"ok\":false,\"error\":{\"message\":\"空响应\"}}";
                pc->done = true;
                pc->cv.notify_all();
                return;
            }
            pc->response = responseJson ? responseJson : "{\"ok\":false,\"error\":{\"message\":\"空响应\"}}";
            pc->done = true;
            engine->completedAsync.push_back(callId);
        }
        (void)isAsync;
        engine->cv.notify_all();
    }

} // extern "C"
