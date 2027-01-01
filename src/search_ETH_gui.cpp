#include <wx/wx.h>
#include <wx/aboutdlg.h>
#include <wx/artprov.h>
#include <wx/filename.h>
#include <wx/process.h>
#include <wx/stdpaths.h>
#include <wx/timer.h>
#include <cerrno>
#include <cstring>
#include <string>
#ifdef __WXMSW__
#include <windows.h>
#else
#include <signal.h>
#include <sys/types.h>
#include <unistd.h>
#endif

namespace {
enum {
    ID_START_SEARCH = wxID_HIGHEST + 1,
    ID_STOP_SEARCH,
    ID_OUTPUT_TIMER,
    ID_SEARCH_PROCESS,
    ID_HELP_ABOUT,
    ID_HELP_LICENSE
};

bool StopProcess(long process_id, bool force) {
#ifdef __WXMSW__
    wxSignal sig = force ? wxSIGKILL : wxSIGTERM;
    return wxProcess::Kill(process_id, sig, wxKILL_CHILDREN) == wxKILL_OK;
#else
    int sig = force ? SIGKILL : SIGTERM;
    if (kill(static_cast<pid_t>(process_id), sig) == 0) return true;
    return errno == ESRCH;
#endif
}

wxString DecodeLineUtf8(const std::string &raw) {
    if (raw.empty()) return wxString();
    wxString decoded = wxString::FromUTF8(raw.data(), raw.size());
    if (decoded.empty())
        decoded = wxString::From8BitData(raw.data(), raw.size());
    return decoded;
}

class SearchFrame final : public wxFrame {
public:
    SearchFrame()
        : wxFrame(nullptr, wxID_ANY, "Search ETH", wxDefaultPosition, wxSize(820, 700)),
          output_timer_(this, ID_OUTPUT_TIMER) {
        SetMinSize(wxSize(680, 540));
        CreateStatusBar(2);
        int status_widths[] = {-1, 120};
        SetStatusWidths(2, status_widths);
        SetStatusText("Waiting for device", 0);
        SetStatusText("Ready", 1);
        SetIconFromPng();

        auto *menu_bar = new wxMenuBar();
        auto *help_menu = new wxMenu();
        help_menu->Append(ID_HELP_ABOUT, "&About");
        help_menu->Append(ID_HELP_LICENSE, "MIT &License");
        menu_bar->Append(help_menu, "&Help");
        SetMenuBar(menu_bar);

        toolbar_ = CreateToolBar(wxTB_HORIZONTAL | wxTB_TEXT | wxTB_FLAT | wxTB_NODIVIDER);
        toolbar_->AddTool(ID_START_SEARCH, "Search",
                          wxArtProvider::GetBitmap(wxART_FIND, wxART_TOOLBAR, wxSize(24, 24)),
                          "Start search");
        toolbar_->AddTool(ID_STOP_SEARCH, "Stop",
                          wxArtProvider::GetBitmap(wxART_STOP, wxART_TOOLBAR, wxSize(24, 24)),
                          "Stop search");
        toolbar_->EnableTool(ID_STOP_SEARCH, false);
        toolbar_->Realize();

        auto *panel = new wxPanel(this);
        auto *root = new wxBoxSizer(wxVERTICAL);
        auto *fields = new wxFlexGridSizer(2, 8, 8);
        fields->AddGrowableCol(1, 1);

        fields->Add(new wxStaticText(panel, wxID_ANY, "Private key template"),
                    0, wxALIGN_CENTER_VERTICAL);
        key_input_ = new wxTextCtrl(panel, wxID_ANY, wxEmptyString,
                                    wxDefaultPosition, wxDefaultSize, wxTE_PROCESS_ENTER);
        key_input_->SetHint("64 hex digits; ? for one digit; trailing * for suffix");
        fields->Add(key_input_, 1, wxEXPAND);

        fields->Add(new wxStaticText(panel, wxID_ANY, "Ethereum address"),
                    0, wxALIGN_CENTER_VERTICAL);
        address_input_ = new wxTextCtrl(panel, wxID_ANY, wxEmptyString,
                                        wxDefaultPosition, wxDefaultSize, wxTE_PROCESS_ENTER);
        address_input_->SetHint("40 hex digits, with optional 0x prefix");
        fields->Add(address_input_, 1, wxEXPAND);

        root->Add(fields, 0, wxEXPAND | wxALL, 12);

        auto *metrics_box = new wxStaticBoxSizer(wxVERTICAL, panel, "Search status");
        auto *metrics = new wxFlexGridSizer(2, 8, 8);
        metrics->AddGrowableCol(1, 1);
        AddReadOnlyMetric(panel, metrics, "Keys to search", &candidate_value_, "—");
        AddReadOnlyMetric(panel, metrics, "Keys per second", &rate_value_, "—");
        AddReadOnlyMetric(panel, metrics, "Time used", &elapsed_value_, "00:00:00");
        AddReadOnlyMetric(panel, metrics, "Estimated time remaining", &eta_value_, "—");
        metrics_box->Add(metrics, 1, wxEXPAND | wxALL, 8);
        root->Add(metrics_box, 0, wxEXPAND | wxLEFT | wxRIGHT | wxBOTTOM, 12);

        auto *result_box = new wxStaticBoxSizer(wxVERTICAL, panel, "Recovered private key");
        result_value_ = new wxTextCtrl(panel, wxID_ANY, wxEmptyString,
                                       wxDefaultPosition, wxDefaultSize, wxTE_READONLY);
        result_value_->SetFont(wxFont(wxFontInfo(11).Family(wxFONTFAMILY_TELETYPE)));
        result_box->Add(result_value_, 0, wxEXPAND | wxALL, 8);
        root->Add(result_box, 0, wxEXPAND | wxLEFT | wxRIGHT | wxBOTTOM, 12);

        auto *log_box = new wxStaticBoxSizer(wxVERTICAL, panel, "Search log");
        output_ = new wxTextCtrl(panel, wxID_ANY, wxEmptyString,
                                 wxDefaultPosition, wxDefaultSize,
                                 wxTE_MULTILINE | wxTE_READONLY | wxTE_DONTWRAP);
        output_->SetFont(wxFont(wxFontInfo(10).Family(wxFONTFAMILY_TELETYPE)));
        log_box->Add(output_, 1, wxEXPAND | wxALL, 8);
        root->Add(log_box, 1, wxEXPAND | wxLEFT | wxRIGHT | wxBOTTOM, 12);
        panel->SetSizer(root);

        Bind(wxEVT_TOOL, &SearchFrame::OnStartSearch, this, ID_START_SEARCH);
        Bind(wxEVT_TOOL, &SearchFrame::OnStopSearch, this, ID_STOP_SEARCH);
        key_input_->Bind(wxEVT_TEXT_ENTER, &SearchFrame::OnStartSearch, this);
        address_input_->Bind(wxEVT_TEXT_ENTER, &SearchFrame::OnStartSearch, this);
        Bind(wxEVT_TIMER, &SearchFrame::OnOutputTimer, this, ID_OUTPUT_TIMER);
        Bind(wxEVT_END_PROCESS, &SearchFrame::OnProcessEnded, this, ID_SEARCH_PROCESS);
        Bind(wxEVT_MENU, &SearchFrame::OnAbout, this, ID_HELP_ABOUT);
        Bind(wxEVT_MENU, &SearchFrame::OnLicense, this, ID_HELP_LICENSE);
        Bind(wxEVT_CLOSE_WINDOW, &SearchFrame::OnClose, this);
    }

private:
    void OnAbout(wxCommandEvent &) {
        wxAboutDialogInfo info;
        info.SetName("Search ETH");
        info.SetVersion("1.0");
        info.SetDescription("Ethereum private key recovery search tool.");
        info.SetLicense("MIT License");
        wxAboutBox(info, this);
    }

    void OnLicense(wxCommandEvent &) {
        static const wxString license =
            "MIT License\n\n"
            "Copyright (c) 2027 search_ETH_CUDA contributors\n\n"
            "Permission is hereby granted, free of charge, to any person obtaining a copy\n"
            "of this software and associated documentation files (the \"Software\"), to deal\n"
            "in the Software without restriction, including without limitation the rights\n"
            "to use, copy, modify, merge, publish, distribute, sublicense, and/or sell\n"
            "copies of the Software, and to permit persons to whom the Software is\n"
            "furnished to do so, subject to the following conditions:\n\n"
            "The above copyright notice and this permission notice shall be included in all\n"
            "copies or substantial portions of the Software.\n\n"
            "THE SOFTWARE IS PROVIDED \"AS IS\", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR\n"
            "IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,\n"
            "FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE\n"
            "AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER\n"
            "LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,\n"
            "OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE\n"
            "SOFTWARE.";
        wxDialog dialog(this, wxID_ANY, "MIT License", wxDefaultPosition, wxSize(620, 460),
                        wxDEFAULT_DIALOG_STYLE | wxRESIZE_BORDER);
        auto *layout = new wxBoxSizer(wxVERTICAL);
        auto *text = new wxTextCtrl(&dialog, wxID_ANY, license, wxDefaultPosition,
                                    wxDefaultSize, wxTE_MULTILINE | wxTE_READONLY | wxTE_DONTWRAP);
        layout->Add(text, 1, wxEXPAND | wxALL, 10);
        layout->Add(dialog.CreateButtonSizer(wxOK), 0, wxEXPAND | wxLEFT | wxRIGHT | wxBOTTOM, 10);
        dialog.SetSizerAndFit(layout);
        dialog.SetSize(wxSize(620, 460));
        dialog.Centre();
        dialog.ShowModal();
    }

    static void AddReadOnlyMetric(wxWindow *parent, wxFlexGridSizer *grid,
                                  const wxString &label, wxTextCtrl **control,
                                  const wxString &initial) {
        grid->Add(new wxStaticText(parent, wxID_ANY, label), 0, wxALIGN_CENTER_VERTICAL);
        *control = new wxTextCtrl(parent, wxID_ANY, initial,
                                  wxDefaultPosition, wxDefaultSize, wxTE_READONLY);
        grid->Add(*control, 1, wxEXPAND);
    }

    void SetIconFromPng() {
        wxFileName exe_path(wxStandardPaths::Get().GetExecutablePath());
        wxString exe_dir = exe_path.GetPath();

        // Check next to executable (build tree) and installed XDG icon path.
        wxString candidates[] = {
            wxFileName(exe_dir, "Search_ETH.png").GetFullPath(),
            wxFileName(exe_dir, "search_ETH.png").GetFullPath(),
            wxFileName(exe_dir + "/../share/icons/hicolor/256x256/apps", "search_ETH.png").GetFullPath()
        };

        wxImage image;
        for (const wxString &candidate : candidates) {
            if (wxFileName::FileExists(candidate)) {
                wxImage loaded(candidate, wxBITMAP_TYPE_PNG);
                if (loaded.IsOk()) {
                    image = loaded;
                    break;
                }
            }
        }
        if (!image.IsOk()) return;

        wxIconBundle icons;
        const int sizes[] = {16, 24, 32, 48, 64, 128, 256};
        for (int size : sizes) {
            wxBitmap bitmap(image.Scale(size, size, wxIMAGE_QUALITY_HIGH));
            wxIcon icon;
            icon.CopyFromBitmap(bitmap);
            if (icon.IsOk()) icons.AddIcon(icon);
        }
        if (!icons.IsEmpty()) {
            SetIcon(icons.GetIcon(wxSize(32, 32)));
            SetIcons(icons);
        }
    }

    void SetControlsRunning(bool running) {
        toolbar_->EnableTool(ID_START_SEARCH, !running);
        toolbar_->EnableTool(ID_STOP_SEARCH, running);
        key_input_->Enable(!running);
        address_input_->Enable(!running);
    }

    void HandleOutputLine(wxString line, bool machine_stream) {
        if (machine_stream && line.StartsWith("@GUI|")) {
            wxString record = line.Mid(5);
            int separator = record.Find('|');
            wxString type = separator == wxNOT_FOUND ? record : record.Left(separator);
            wxString value = separator == wxNOT_FOUND ? wxString() : record.Mid(separator + 1);

            if (type == "DEVICE") {
                SetStatusText(value, 0);
            } else if (type == "TOTAL") {
                int exact_separator = value.Find('|');
                if (exact_separator != wxNOT_FOUND)
                    candidate_value_->SetValue(value.Left(exact_separator) + " (" +
                                               value.Mid(exact_separator + 1) + ")");
                else
                    candidate_value_->SetValue(value);
            } else if (type == "PROGRESS") {
                int eta_separator = value.Find('|');
                if (eta_separator != wxNOT_FOUND) {
                    wxString eta_and_rate = value.Mid(eta_separator + 1);
                    int rate_separator = eta_and_rate.Find('|');
                    elapsed_value_->SetValue(value.Left(eta_separator));
                    if (rate_separator != wxNOT_FOUND) {
                        eta_value_->SetValue(eta_and_rate.Left(rate_separator));
                        rate_value_->SetValue(eta_and_rate.Mid(rate_separator + 1));
                    } else {
                        eta_value_->SetValue(eta_and_rate);
                    }
                }
            } else if (type == "ELAPSED") {
                elapsed_value_->SetValue(value);
            } else if (type == "RESULT") {
                not_found_ = (value == "NOT_FOUND");
                result_value_->SetValue(not_found_ ? "No key found" : value);
            }
            return;
        }
        output_->AppendText(line + "\n");
    }

    void DrainStream(wxInputStream *stream, std::string &pending, bool machine_stream) {
        if (!stream) return;
        while (stream->CanRead()) {
            char buffer[4096];
            stream->Read(buffer, sizeof buffer);
            size_t count = stream->LastRead();
            if (!count) break;
            pending.append(buffer, count);
            for (;;) {
                size_t newline = pending.find('\n');
                if (newline == std::string::npos) break;
                std::string raw_line = pending.substr(0, newline);
                pending.erase(0, newline + 1);
                // Strip trailing \r and keep only text after any carriage-return overwrite
                // so progress updates never flood the log widget.
                while (!raw_line.empty() && raw_line.back() == '\r')
                    raw_line.pop_back();
                size_t last_cr = raw_line.rfind('\r');
                if (last_cr != std::string::npos)
                    raw_line.erase(0, last_cr + 1);
                HandleOutputLine(DecodeLineUtf8(raw_line), machine_stream);
            }
        }
    }

    void DrainOutput() {
        if (!process_) return;
        DrainStream(process_->GetInputStream(), pending_stdout_, false);
        DrainStream(process_->GetErrorStream(), pending_stderr_, true);
    }

    void OnStartSearch(wxCommandEvent &) {
        if (process_) return;

        wxString key = key_input_->GetValue();
        wxString address = address_input_->GetValue();
        key.Trim(true).Trim(false);
        address.Trim(true).Trim(false);
        if (key.empty() || address.empty()) {
            wxMessageBox("Enter both the key template and Ethereum address.",
                         "Missing input", wxOK | wxICON_INFORMATION, this);
            return;
        }

        wxFileName cli_path(wxStandardPaths::Get().GetExecutablePath());
        cli_path.SetFullName("search_ETH_cli");
#ifdef __WXMSW__
        cli_path.SetExt("exe");
#endif
        if (!cli_path.FileExists()) {
            wxMessageBox("Could not find search_ETH_cli beside the GUI application.",
                         "Missing search engine", wxOK | wxICON_ERROR, this);
            return;
        }

        wxString cli_executable = cli_path.GetFullPath();

        output_->Clear();
        pending_stdout_.clear();
        pending_stderr_.clear();
        candidate_value_->SetValue("Calculating...");
        rate_value_->SetValue("—");
        elapsed_value_->SetValue("00:00:00");
        eta_value_->SetValue("Estimating...");
        result_value_->Clear();
        stop_requested_ = false;
        not_found_ = false;
        SetStatusText("Waiting for device", 0);
        SetStatusText("Starting...", 1);

        process_ = new wxProcess(this, ID_SEARCH_PROCESS);
        process_->Redirect();
        wxString gui_option = "--gui";
        const wxChar *argv[] = {cli_executable.c_str(), gui_option.c_str(), nullptr};
        process_id_ = wxExecute(argv, wxEXEC_ASYNC, process_);
        if (process_id_ == 0) {
            delete process_;
            process_ = nullptr;
            SetStatusText("Could not start search", 1);
            return;
        }

        wxOutputStream *child_input = process_->GetOutputStream();
        wxCharBuffer key_utf8 = key.ToUTF8();
        wxCharBuffer address_utf8 = address.ToUTF8();
        bool write_ok = child_input && child_input->IsOk() && key_utf8.data() && address_utf8.data();
        if (write_ok) {
            child_input->Write(key_utf8.data(), key_utf8.length());
            child_input->Write("\n", 1);
            child_input->Write(address_utf8.data(), address_utf8.length());
            child_input->Write("\n", 1);
            write_ok = child_input->IsOk();
        }
        if (child_input) child_input->Close();
        if (!write_ok) {
            StopProcess(process_id_, true);
            process_->Detach();
            process_ = nullptr;
            process_id_ = 0;
            SetStatusText("Could not send input to search engine", 1);
            return;
        }

        SetControlsRunning(true);
        SetStatusText("Searching", 1);
        output_timer_.Start(100);
    }

    void OnStopSearch(wxCommandEvent &) {
        if (!process_ || process_id_ == 0) return;
        // Send SIGTERM on first click; escalate to SIGKILL if clicked again.
        bool force = stop_requested_;
        if (!StopProcess(process_id_, force)) {
            SetStatusText("Could not stop search", 1);
            return;
        }
        stop_requested_ = true;
        SetStatusText(force ? "Force stopping..." : "Stopping...", 1);
    }

    void OnOutputTimer(wxTimerEvent &) { DrainOutput(); }

    void OnProcessEnded(wxProcessEvent &event) {
        DrainOutput();
        if (!pending_stdout_.empty()) {
            while (!pending_stdout_.empty() && pending_stdout_.back() == '\r')
                pending_stdout_.pop_back();
            size_t last_cr = pending_stdout_.rfind('\r');
            if (last_cr != std::string::npos)
                pending_stdout_.erase(0, last_cr + 1);
            HandleOutputLine(DecodeLineUtf8(pending_stdout_), false);
        }
        if (!pending_stderr_.empty()) {
            while (!pending_stderr_.empty() && pending_stderr_.back() == '\r')
                pending_stderr_.pop_back();
            HandleOutputLine(DecodeLineUtf8(pending_stderr_), true);
        }
        pending_stdout_.clear();
        pending_stderr_.clear();
        output_timer_.Stop();

        wxString status_text;
        wxString eta_text;
        if (stop_requested_) {
            status_text = "Stopped";
            eta_text = "Stopped";
        } else if (event.GetExitCode() == 0) {
            status_text = "Found";
            eta_text = "Complete";
        } else if (not_found_) {
            status_text = "Not found";
            eta_text = "Complete";
        } else {
            status_text = "Search failed";
            eta_text = "—";
        }
        SetStatusText(status_text, 1);
        eta_value_->SetValue(eta_text);
        output_->AppendText("\n");
        delete process_;
        process_ = nullptr;
        process_id_ = 0;
        stop_requested_ = false;
        not_found_ = false;
        SetControlsRunning(false);
    }

    void OnClose(wxCloseEvent &event) {
        output_timer_.Stop();
        if (process_ && process_id_ != 0) {
            StopProcess(process_id_, true);
            // Detach so wxWidgets safely reaps and frees the wxProcess object after exit.
            process_->Detach();
            process_ = nullptr;
            process_id_ = 0;
        }
        event.Skip();
    }

    wxTextCtrl *key_input_ = nullptr;
    wxTextCtrl *address_input_ = nullptr;
    wxTextCtrl *output_ = nullptr;
    wxTextCtrl *candidate_value_ = nullptr;
    wxTextCtrl *rate_value_ = nullptr;
    wxTextCtrl *elapsed_value_ = nullptr;
    wxTextCtrl *eta_value_ = nullptr;
    wxTextCtrl *result_value_ = nullptr;
    wxToolBar *toolbar_ = nullptr;
    wxProcess *process_ = nullptr;
    long process_id_ = 0;
    bool stop_requested_ = false;
    bool not_found_ = false;
    std::string pending_stdout_;
    std::string pending_stderr_;
    wxTimer output_timer_;
};

class SearchApp final : public wxApp {
public:
    bool OnInit() override {
        SetAppName("search_ETH");
        SetAppDisplayName("Search ETH");
        wxInitAllImageHandlers();
        auto *frame = new SearchFrame();
        SetTopWindow(frame);
        frame->Show();
        return true;
    }
};
} // namespace

wxIMPLEMENT_APP(SearchApp);
