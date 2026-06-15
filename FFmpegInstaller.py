import os
import sys
import zipfile
import subprocess
import threading
import shutil
import ctypes
import webbrowser
from pathlib import Path

import tkinter as tk
from tkinter import ttk, messagebox, filedialog

def is_admin():
    try:
        return ctypes.windll.shell32.IsUserAnAdmin() != 0
    except AttributeError:
        return False

def run_powershell_command(command):
    try:
        result = subprocess.run(
            ["powershell", "-NoProfile", "-Command", command],
            capture_output=True, text=True, check=False
        )
        return result.stdout.strip(), result.stderr.strip(), result.returncode
    except Exception as e:
        return "", str(e), -1

def set_environment_path(path_to_add):
    current_path = os.environ.get("PATH", "")
    if path_to_add.lower() not in current_path.lower():
        new_path = f"{path_to_add};{current_path}"
        command = f'setx /m PATH "{new_path}"'
        _, stderr, code = run_powershell_command(command)
        if code != 0:
            raise RuntimeError(f"Не удалось добавить PATH: {stderr}")
        os.environ["PATH"] = new_path
    return True

def install_with_winget(update_status):
    update_status("Установка через winget...")
    command = 'winget install ffmpeg --accept-package-agreements --accept-source-agreements'
    try:
        result = subprocess.run(command, shell=True, capture_output=True, text=True, timeout=120)
        if result.returncode == 0:
            update_status("Установка через winget завершена успешно.")
            return True
        else:
            error_msg = result.stderr.strip() or result.stdout.strip()
            update_status(f"Ошибка winget: {error_msg[:100]}")
            return False
    except FileNotFoundError:
        update_status("winget не найден в системе.")
        return False
    except subprocess.TimeoutExpired:
        update_status("Превышено время ожидания winget.")
        return False
    except Exception as e:
        update_status(f"Ошибка при запуске winget: {e}")
        return False

def extract_and_move_ffmpeg(zip_path, update_status):
    update_status("Извлечение файлов в C:\\...")
    extract_to = "C:\\"
    
    try:
        test_file = Path("C:\\_test_write.tmp")
        test_file.touch()
        test_file.unlink()
    except PermissionError:
        raise PermissionError("Нет прав на запись в корень диска C:. Запустите программу от имени администратора.")

    with zipfile.ZipFile(zip_path, 'r') as zf:
        zf.extractall(extract_to)

    extracted_items = os.listdir(extract_to)
    source_folder = None
    for item in extracted_items:
        if item.startswith("ffmpeg-") and item.endswith("-full_build"):
            source_folder = os.path.join(extract_to, item)
            break
    if not source_folder:
        raise FileNotFoundError("Не найдена распакованная папка ffmpeg-*-full_build. Убедитесь, что вы выбрали правильный zip-файл.")

    target_folder = "C:\\ffmpeg"
    if os.path.exists(target_folder):
        update_status("Удаление существующей папки C:\\ffmpeg...")
        shutil.rmtree(target_folder, ignore_errors=True)
    shutil.move(source_folder, target_folder)
    update_status("Файлы извлечены и перемещены в C:\\ffmpeg")
    return True

def install_ffmpeg_gui(update_status, finish_callback, root_window):
    try:
        update_status("Проверка winget...")
        if install_with_winget(update_status):
            finish_callback(True, "Программа была успешно установлена через winget!")
            return

        update_status("winget не сработал. Переход к ручной установке...")
        update_status("Открываю страницу с релизами FFmpeg...")
        webbrowser.open("https://github.com/GyanD/codexffmpeg/releases")

        update_status("Пожалуйста, скачайте файл *-full_build.zip и выберите его в диалоге.")
        zip_path_var = []

        def ask_zip_file():
            file_path = filedialog.askopenfilename(
                title="Выберите скачанный архив ffmpeg (полный, full_build.zip)",
                filetypes=[("ZIP archives", "*.zip"), ("All files", "*.*")]
            )
            zip_path_var.append(file_path)

        root_window.after(0, ask_zip_file)
        while not zip_path_var:
            root_window.update()
            root_window.after(100)
        zip_path = zip_path_var[0]
        if not zip_path or not os.path.exists(zip_path):
            raise Exception("Файл не выбран или не существует.")

        update_status("Архив выбран. Распаковка...")
        extract_and_move_ffmpeg(zip_path, update_status)

        update_status("Добавление C:\\ffmpeg\\bin в системный PATH...")
        set_environment_path("C:\\ffmpeg\\bin")
        update_status("Переменная PATH обновлена.")

        finish_callback(True, "Программа была успешно установлена вручную!")
    except PermissionError as e:
        finish_callback(False, f"Ошибка прав доступа: {e}\nЗапустите установщик от имени администратора.")
    except Exception as e:
        finish_callback(False, f"Программа не смогла установиться :(\n\nДетали: {e}")

class FFmpegInstallerApp:
    def __init__(self, root):
        self.root = root
        self.root.title("Установщик FFmpeg")
        self.root.geometry("500x200")
        self.root.resizable(False, False)
        
        try:
            self.root.iconbitmap(sys.argv[0])
        except:
            pass
        
        self.center_window()

        if not is_admin():
            answer = messagebox.askyesno(
                "Недостаточно прав",
                "Установщик не может работать без прав администратора.\n"
                "Хотите перезапустить программу с правами администратора?\n"
                "(При отказе установщик автоматически закроется)"
            )
            if answer:
                self.restart_as_admin()
            else:
                self.root.destroy()
                sys.exit(0)
            return

        self.main_frame = ttk.Frame(root)
        self.main_frame.pack(expand=True, fill='both')

        self.title_label = ttk.Label(self.main_frame, text="Установщик FFmpeg", font=('Arial', 12, 'bold'))
        self.title_label.pack(pady=(20, 10))

        self.btn_install = ttk.Button(self.main_frame, text="Установить ffmpeg", command=self.start_installation)
        self.btn_install.pack(pady=10)

        self.progress = ttk.Progressbar(self.main_frame, mode='indeterminate', length=400)
        self.status_label = ttk.Label(self.main_frame, text="Нажмите кнопку для начала установки.")
        self.status_label.pack(pady=5)

        self.installation_running = False

    def center_window(self):
        self.root.update_idletasks()
        width = self.root.winfo_width()
        height = self.root.winfo_height()
        x = (self.root.winfo_screenwidth() // 2) - (width // 2)
        y = (self.root.winfo_screenheight() // 2) - (height // 2)
        self.root.geometry(f"{width}x{height}+{x}+{y}")

    def restart_as_admin(self):
        try:
            self.root.destroy()
            ctypes.windll.shell32.ShellExecuteW(
                None, "runas", sys.executable, " ".join(sys.argv), None, 1
            )
        except Exception as e:
            messagebox.showerror("Ошибка", f"Не удалось перезапустить программу от имени администратора:\n{e}")
            sys.exit(1)

    def update_status(self, text):
        self.status_label.config(text=text)
        self.root.update_idletasks()

    def finish_installation(self, success, message):
        self.progress.stop()
        self.progress.pack_forget()
        self.installation_running = False
        self.btn_install.config(state="normal")
        if success:
            messagebox.showinfo("Успех", message)
        else:
            messagebox.showerror("Провал", message)

    def start_installation(self):
        if self.installation_running:
            messagebox.showwarning("Занято", "Установка уже выполняется, подождите.")
            return
        self.installation_running = True
        self.btn_install.config(state="disabled")
        self.progress.pack(pady=10)
        self.progress.start(10)

        thread = threading.Thread(
            target=install_ffmpeg_gui,
            args=(self.update_status, self.finish_installation, self.root),
            daemon=True
        )
        thread.start()

if __name__ == "__main__":
    root = tk.Tk()
    app = FFmpegInstallerApp(root)
    root.mainloop()