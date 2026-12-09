#include "profiler.h"

#include "ps2_runtime.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

#include <cxxabi.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <pthread.h>
#include <unistd.h>

namespace vcs
{
    // Linux: the sampler thread sends SIGPROF to each sampled thread (tgkill); the handler hands its RIP back. macOS: the
    // sampler suspends each sampled thread (a Mach thread port), reads its PC and resumes it. Same reports as on Windows
    // (guest functions, host symbols, [spike] frames, VCS_PROFILE_GUEST_FILE); VCS_PROFILE_CALLERS and
    // VCS_PROFILE_LINES are Windows only - `perf record -g` / Instruments cover them here (docs/LINUX.md, MACOS.md).
    namespace
    {
        using SampledThread = thread_act_t;
        std::atomic<int64_t> g_lastFrameNs{0}, g_spikeFromNs{0}, g_spikeToNs{0};
        int64_t g_spikeMs = 0;
        std::atomic<uintptr_t> g_sampledRip{0};
        std::atomic<bool> g_sampleReady{false};

        int64_t nowNs()
        {
            return std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now().time_since_epoch()).count();
        }


        // one sample of a thread's PC; false when the thread is gone
        bool samplePc(SampledThread thread, uintptr_t &pc, bool &got)
        {
            got = false;
            if (thread_suspend(thread) != KERN_SUCCESS)
                return false;
            arm_thread_state64_t state{};
            mach_msg_type_number_t count = ARM_THREAD_STATE64_COUNT;
            if (thread_get_state(thread, ARM_THREAD_STATE64, reinterpret_cast<thread_state_t>(&state), &count) == KERN_SUCCESS)
            {
                pc = static_cast<uintptr_t>(arm_thread_state64_get_pc(state));
                got = true;
            }
            thread_resume(thread);
            return true;
        }

        struct HostFn
        {
            uintptr_t host;
            uint32_t guest; // lowest guest address mapped to this host function = its start
        };

        std::vector<HostFn> buildHostMap()
        {
            std::unordered_map<uintptr_t, uint32_t> lowest;
            for (uint32_t slot = 0; slot < g_ps2RecompiledFunctionTableSlotCount; ++slot)
                if (auto fn = g_ps2RecompiledFunctionTable[slot])
                {
                    const uintptr_t host = reinterpret_cast<uintptr_t>(fn);
                    const uint32_t guest = g_ps2RecompiledFunctionTableBase + slot * 4u;
                    auto [it, inserted] = lowest.emplace(host, guest);
                    if (!inserted && guest < it->second)
                        it->second = guest;
                }
            std::vector<HostFn> map;
            for (const auto &[host, guest] : lowest)
                map.push_back({host, guest});
            std::sort(map.begin(), map.end(), [](const HostFn &a, const HostFn &b) { return a.host < b.host; });
            return map;
        }

        // the threads named in VCS_PROFILE_THREAD (default GameThread): Linux by /proc/self/task/*/comm, macOS by the
        // task's threads' pthread names
        std::vector<std::pair<SampledThread, std::string>> findThreads()
        {
            std::vector<std::string> wanted{"GameThread"};
            if (const char *thread = std::getenv("VCS_PROFILE_THREAD"))
            {
                wanted.clear();
                for (const char *p = thread; *p;)
                {
                    const char *comma = std::strchr(p, ',');
                    const char *e = comma ? comma : p + std::strlen(p);
                    wanted.emplace_back(p, e);
                    p = comma ? comma + 1 : e;
                }
            }
            std::vector<std::pair<SampledThread, std::string>> out;
            thread_act_array_t list = nullptr;
            mach_msg_type_number_t n = 0;
            if (task_threads(mach_task_self(), &list, &n) != KERN_SUCCESS)
                return out;
            for (mach_msg_type_number_t i = 0; i < n; ++i)
            {
                char name[64] = {};
                bool keep = false;
                if (pthread_t pt = pthread_from_mach_thread_np(list[i]))
                {
                    pthread_getname_np(pt, name, sizeof(name));
                    for (const std::string &w : wanted)
                        keep = keep || w == name;
                }
                if (keep)
                    out.emplace_back(list[i], name); // the send right is kept: sampled until the run ends
                else
                    mach_port_deallocate(mach_task_self(), list[i]);
            }
            vm_deallocate(mach_task_self(), reinterpret_cast<vm_address_t>(list), n * sizeof(thread_act_t));
            return out;
        }

        // A host address's symbol (demangled) and its function's size, from the exe's dynamic symbols (-rdynamic)
        bool hostSymbol(uintptr_t addr, std::string *name, uintptr_t *start, uint64_t *size)
        {
            Dl_info info{};
            // Mach-O's dladdr has no symbol size: the caller bounds a generated function by the next one (0 here)
            if (!dladdr(reinterpret_cast<void *>(addr), &info) || !info.dli_sname)
                return false;
            const struct
            {
                uint64_t st_size;
            } *sym = nullptr;
            if (name)
            {
                int status = 0;
                char *plain = abi::__cxa_demangle(info.dli_sname, nullptr, nullptr, &status);
                *name = status == 0 && plain ? plain : info.dli_sname;
                std::free(plain);
            }
            if (start)
                *start = reinterpret_cast<uintptr_t>(info.dli_saddr);
            if (size)
                *size = sym ? sym->st_size : 0;
            return true;
        }
    }

    void startProfiler(PS2Runtime &runtime)
    {
        const char *env = std::getenv("VCS_PROFILE");
        if (!env || !*env)
            return;
        const double reportSeconds = std::atof(env) > 0.0 ? std::atof(env) : 5.0;
        if (const char *spikes = std::getenv("VCS_PROFILE_SPIKES"))
            g_spikeMs = std::atoll(spikes);
        if (std::getenv("VCS_PROFILE_CALLERS") || std::getenv("VCS_PROFILE_LINES"))
            std::fprintf(stderr, "[profile] VCS_PROFILE_CALLERS / VCS_PROFILE_LINES are Windows only: use perf record -g on Linux\n");

        std::thread([&runtime, reportSeconds]() {
            const std::vector<HostFn> map = buildHostMap();
            // is the host function at `host` generated code (FUN_*, not a hook), and how long is it (symbol size)
            struct GeneratedInfo
            {
                bool generated = false;
                uint64_t size = 0x100000u; // unknown size: a 1 MB window
            };
            std::unordered_map<uintptr_t, GeneratedInfo> generatedCache;
            auto withinGenerated = [&generatedCache, &map](uintptr_t host, uintptr_t pc) {
                (void)map; // macOS bounds a function by the next one
                auto found = generatedCache.find(host);
                if (found == generatedCache.end())
                {
                    GeneratedInfo info;
                    std::string name;
                    uintptr_t start = 0;
                    uint64_t size = 0;
                    const bool known = hostSymbol(host, &name, &start, &size);
                    // generated functions are exported (-rdynamic): one dladdr cannot name is a hook (an anonymous
                    // namespace's replaceFunction target) - counting it as generated with a 1 MB window charged the host
                    // code after it to the hooked guest function (FUN_003298D8's 5%, PERFORMANCE.md 28)
                    info.generated = known && name.find("FUN_") != std::string::npos;
                    if (known && size && start == host)
                        info.size = size;
                    // no symbol sizes in Mach-O's dladdr: up to the next generated function
                    if (known && start == host)
                    {
                        auto next = std::upper_bound(map.begin(), map.end(), host, [](uintptr_t v, const HostFn &f) { return v < f.host; });
                        if (next != map.end())
                            info.size = std::min<uint64_t>(info.size, next->host - host);
                    }
                    found = generatedCache.emplace(host, info).first;
                }
                return found->second.generated && pc - host < found->second.size;
            };
            auto symbolName = [](uintptr_t addr) {
                std::string name;
                if (hostSymbol(addr, &name, nullptr, nullptr))
                    return name;
                Dl_info info{};
                if (dladdr(reinterpret_cast<void *>(addr), &info) && info.dli_fname)
                {
                    const char *leaf = std::strrchr(info.dli_fname, '/');
                    return std::string(leaf ? leaf + 1 : info.dli_fname) + "!?";
                }
                return std::string("?");
            };
            std::vector<std::pair<SampledThread, std::string>> threads;
            std::unordered_map<uint32_t, uint64_t> hits;   // guest function -> samples
            std::unordered_map<uintptr_t, uint64_t> other; // host RIP -> samples
            uint64_t total = 0;
            auto lastReport = std::chrono::steady_clock::now(), lastLook = std::chrono::steady_clock::time_point{};
            struct Timed
            {
                int64_t ns;
                uint32_t guest; // 0: host code
                uintptr_t rip;
                uint32_t thread;
            };
            std::vector<Timed> recent;
            int spikesReported = 0;
            size_t wantedCount = 1;
            for (const char *p = std::getenv("VCS_PROFILE_THREAD"); p && *p; ++p)
                wantedCount += *p == ',';
            while (!runtime.isStopRequested())
            {
                std::this_thread::sleep_for(std::chrono::microseconds(500));
                if (threads.size() < wantedCount && std::chrono::steady_clock::now() - lastLook > std::chrono::seconds(1))
                {
                    lastLook = std::chrono::steady_clock::now();
                    threads = findThreads();
                }
                for (size_t ti = 0; ti < threads.size(); ++ti)
                {
                    uintptr_t rip = 0;
                    bool got = false;
                    if (!samplePc(threads[ti].first, rip, got))
                    {
                        threads.clear(); // gone: looked for again
                        break;
                    }
                    if (!got)
                        continue;
                    ++total;
                    auto it = std::upper_bound(map.begin(), map.end(), rip, [](uintptr_t v, const HostFn &f) { return v < f.host; });
                    const bool generated = it != map.begin() && it != map.end() && withinGenerated(std::prev(it)->host, rip);
                    if (generated)
                        ++hits[std::prev(it)->guest];
                    else
                        ++other[rip];
                    if (g_spikeMs > 0)
                    {
                        if (recent.size() >= 8192u)
                            recent.erase(recent.begin(), recent.begin() + 4096);
                        recent.push_back({nowNs(), generated ? std::prev(it)->guest : 0u, rip, static_cast<uint32_t>(ti)});
                    }
                }
                if (g_spikeMs > 0 && g_spikeToNs.load(std::memory_order_acquire) != 0)
                {
                    const int64_t from = g_spikeFromNs.load(), to = g_spikeToNs.load();
                    g_spikeToNs.store(0, std::memory_order_release);
                    std::unordered_map<std::string, uint64_t> by;
                    uint64_t n = 0;
                    for (const Timed &t : recent)
                        if (t.ns >= from && t.ns <= to)
                        {
                            ++n;
                            char key[32];
                            if (t.guest)
                                std::snprintf(key, sizeof(key), "guest 0x%08x", t.guest);
                            const std::string who = threads.size() > 1 && t.thread < threads.size() ? threads[t.thread].second + ": " : "";
                            by[who + (t.guest ? std::string(key) : "host " + symbolName(t.rip))]++;
                        }
                    if (n && spikesReported++ < 400)
                    {
                        std::vector<std::pair<std::string, uint64_t>> rows(by.begin(), by.end());
                        std::sort(rows.begin(), rows.end(), [](auto &a, auto &b) { return a.second > b.second; });
                        std::string line;
                        for (size_t i = 0; i < rows.size() && i < 12; ++i)
                            line += " | " + rows[i].first + " " + std::to_string(rows[i].second);
                        static const int64_t startNs = nowNs();
                        std::fprintf(stderr, "[spike] t=%.2f s: %.1f ms frame, %llu samples%s\n", (to - startNs) / 1e9, (to - from) / 1e6,
                                     static_cast<unsigned long long>(n), line.c_str());
                    }
                }
                const auto now = std::chrono::steady_clock::now();
                if (std::chrono::duration<double>(now - lastReport).count() < reportSeconds || total == 0)
                    continue;
                lastReport = now;
                std::vector<std::pair<uint32_t, uint64_t>> top(hits.begin(), hits.end());
                std::sort(top.begin(), top.end(), [](auto &a, auto &b) { return a.second > b.second; });
                uint64_t guestTotal = 0;
                for (const auto &[pc, n] : hits)
                    guestTotal += n;
                std::fprintf(stderr, "[profile] %llu samples, %.1f%% in generated (guest) code\n", static_cast<unsigned long long>(total),
                             100.0 * guestTotal / total);
                for (size_t i = 0; i < top.size() && i < 15; ++i)
                    std::fprintf(stderr, "[profile]   %5.1f%%  guest 0x%08x\n", 100.0 * top[i].second / total, top[i].first);
                static const char *guestFile = std::getenv("VCS_PROFILE_GUEST_FILE");
                static const auto profileStart = std::chrono::steady_clock::now();
                if (guestFile && *guestFile)
                    if (FILE *f = std::fopen(guestFile, "a"))
                    {
                        std::fprintf(f, "window %.0f total %llu\n", std::chrono::duration<double>(now - profileStart).count(),
                                     static_cast<unsigned long long>(total));
                        for (const auto &[pc, n] : top)
                            std::fprintf(f, "0x%08x %llu\n", pc, static_cast<unsigned long long>(n));
                        std::fclose(f);
                    }
                std::unordered_map<std::string, uint64_t> byName;
                for (const auto &[rip, count] : other)
                    byName[symbolName(rip)] += count;
                std::vector<std::pair<std::string, uint64_t>> rest(byName.begin(), byName.end());
                std::sort(rest.begin(), rest.end(), [](auto &a, auto &b) { return a.second > b.second; });
                for (size_t i = 0; i < rest.size() && i < 30; ++i)
                    std::fprintf(stderr, "[profile]   %5.1f%%  host %s\n", 100.0 * rest[i].second / total, rest[i].first.c_str());
                // VCS_PROFILE_RAW=<file>: the samples dladdr could not name, as "module offset count" lines appended per
                // report - for `llvm-symbolizer --obj=<module>` (functions in anonymous namespaces, static libraries)
                static const char *rawPath = std::getenv("VCS_PROFILE_RAW");
                if (rawPath && *rawPath)
                    if (FILE *f = std::fopen(rawPath, "a"))
                    {
                        for (const auto &[rip, count] : other)
                        {
                            std::string name;
                            if (hostSymbol(rip, &name, nullptr, nullptr))
                                continue;
                            Dl_info info{};
                            if (dladdr(reinterpret_cast<void *>(rip), &info) && info.dli_fname && info.dli_fbase)
                                std::fprintf(f, "%s 0x%llx %llu\n", info.dli_fname,
                                             static_cast<unsigned long long>(rip - reinterpret_cast<uintptr_t>(info.dli_fbase)),
                                             static_cast<unsigned long long>(count));
                        }
                        std::fclose(f);
                    }
                std::fflush(stderr);
                hits.clear();
                other.clear();
                total = 0;
            }
        }).detach();
    }

    void profilerFrame()
    {
        if (g_spikeMs <= 0)
            return;
        const int64_t now = nowNs(), last = g_lastFrameNs.exchange(now);
        if (last && now - last > g_spikeMs * 1000000 && g_spikeToNs.load(std::memory_order_acquire) == 0)
        {
            g_spikeFromNs.store(last);
            g_spikeToNs.store(now, std::memory_order_release);
        }
    }
}
