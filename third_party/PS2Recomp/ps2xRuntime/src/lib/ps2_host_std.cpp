// [gta-recomp] See runtime/ps2_host_std.h. The clock / waits: Windows with libc++ only (llvm-mingw); elsewhere the
// header is inline. ps2x::Thread: every platform.
#include "runtime/ps2_host_std.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <exception>
#include <memory>
#include <pthread/qos.h>

namespace ps2x
{
    namespace
    {
        struct Start
        {
            std::function<void()> fn;
            bool interactive;
        };

        void *threadMain(void *arg)
        {
            std::unique_ptr<Start> start(static_cast<Start *>(arg));
            if (start->interactive)
                pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
            start->fn(); // an escaping exception ends the program, as with std::thread
            return nullptr;
        }
    }

    Thread::Thread(size_t stackBytes, bool interactive, std::function<void()> fn)
    {
        pthread_attr_t attr;
        pthread_attr_init(&attr);
        if (stackBytes)
            pthread_attr_setstacksize(&attr, stackBytes);
        auto *start = new Start{std::move(fn), interactive};
        const int err = pthread_create(&m_thread, &attr, threadMain, start);
        pthread_attr_destroy(&attr);
        if (err != 0)
        {
            delete start;
            std::fprintf(stderr, "[thread] pthread_create failed (%d)\n", err);
            std::abort();
        }
        m_running = true;
    }
    Thread::~Thread()
    {
        if (m_running)
            std::terminate();
    }
    bool Thread::joinable() const noexcept { return m_running; }
    void Thread::join()
    {
        if (m_running)
            pthread_join(m_thread, nullptr);
        m_running = false;
    }
    void Thread::detach()
    {
        if (m_running)
            pthread_detach(m_thread);
        m_running = false;
    }
    void Thread::swap(Thread &o) noexcept
    {
        std::swap(m_thread, o.m_thread);
        std::swap(m_running, o.m_running);
    }
}

