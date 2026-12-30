class Api::V1::JobsController < Api::V1::ApplicationController
  skip_before_action :set_cache_headers, only: [:create, :show]
  skip_before_action :set_api_cache_headers, only: [:create, :show]

  def create
    @job = PendingIssueSync.new(params[:url]).enqueue(request.remote_ip)
    if @job.persisted?
      redirect_to api_v1_job_path(@job)
    else
      error = {
        title: "Bad Request",
        details: @job.errors.full_messages
      }
      render json: error, status: 400
    end
  end

  def show
    @job = Job.find(params[:id])
    @job.check_status
  end
end
